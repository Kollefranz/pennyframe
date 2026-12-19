#!/usr/bin/env bash
# Decides, for every open Dependabot PR, whether it merges now. Used by dependency-gate.yml.
# Nobody reviews these PRs, so instead of holding a risky update forever it waits longer:
#
#   CI not green for the PR's head commit   wait (Dependabot updates the PR when a newer version
#                                            comes out; CI runs again)
#   removes a known vulnerability            merge now (Dependabot also skips its cooldown)
#   adds a known vulnerability               wait for a version without it
#   a package gains a capability             wait until the new version is CAP_WAIT_DAYS old
#     (network, files, exec, unsafe, ...)    (a hijacked release that phones home or runs things
#                                            shows up here; the wait gives time to catch it)
#   anything else                            merge (Dependabot's cooldown already let it age)
#
# If a tool breaks, the gate falls back to the long wait instead of stopping: updates slow down but
# never stall for good.
#
# Needs: gh (GH_TOKEN), jq, go, capslock and govulncheck on PATH, run from a checkout of main.
# Nothing here runs dependency code: the tools only load and analyse it, with cgo off.
set -euo pipefail

CAP_WAIT_DAYS=${CAP_WAIT_DAYS:-90}
REPO=${GITHUB_REPOSITORY:?}
SUMMARY=${GITHUB_STEP_SUMMARY:-/dev/stderr}
TMP=$(mktemp -d)
# Analyse what ships: the Windows desktop build.
ANALYSE=(env GOOS=windows CGO_ENABLED=0 GOFLAGS=-mod=mod)
TAGS=desktop,production

say() { echo "$*" >&2; }
report() { echo "| #$1 | $2 | $3 |" >> "$SUMMARY"; say "#$1 $2: $3"; }

# Known vulnerabilities the code really calls, one OSV id per line.
vulns() {
	(cd "$1" && "${ANALYSE[@]}" govulncheck -format json -tags "$TAGS" ./...) |
		jq -r 'select(.finding) | select(.finding.trace[0].function) | .finding.osv' | sort -u
}

# Capabilities the main package reaches, per package, as JSON.
caps_json() {
	(cd "$1" && "${ANALYSE[@]}" capslock -packages . -buildtags "$TAGS" -goos windows -granularity package -output j)
}

# Dependencies and versions from the "updated-dependencies" block of Dependabot's commit message.
updated_deps() {
	gh api "repos/$REPO/commits/$1" --jq .commit.message |
		sed -n '/^---$/,/^\.\.\.$/p' | tr -d "\"'" |
		awk '/dependency-name:/ { name = $NF } /dependency-version:/ { print name, $NF }'
}

# Newest publish time (unix seconds) among the updated Go modules.
newest_publish() {
	local name ver t newest=0
	while read -r name ver; do
		[[ -z $name ]] && continue
		[[ $ver == v* ]] || ver=v$ver
		t=$(go list -m -json "$name@$ver" | jq -r '.Time')
		t=$(date -d "$t" +%s)
		((t > newest)) && newest=$t
	done
	echo "$newest"
}

ci_green() {
	[[ $(gh api "repos/$REPO/actions/runs?head_sha=$1&per_page=30" \
		--jq '[.workflow_runs[] | select(.name == "ci")] | sort_by(.created_at) | last | .conclusion') == success ]]
}

merge() {
	local n=$1 sha=$2 why=$3
	if gh pr merge "$n" --repo "$REPO" --squash --delete-branch --match-head-commit "$sha"; then
		report "$n" merged "$why"
		MERGED=1
	else
		report "$n" waiting "merge refused (usually a conflict; Dependabot rebases it and CI runs again)"
	fi
}

{
	echo "### Dependabot PRs"
	echo
	echo "| PR | Result | Why |"
	echo "| --- | --- | --- |"
} >> "$SUMMARY"

MERGED=0
BASE_READY=0
prs=$(gh api "repos/$REPO/pulls?state=open&per_page=100" \
	--jq '.[] | select(.user.login == "dependabot[bot]") | "\(.number) \(.head.sha) \(.head.ref)"')
[[ -z $prs ]] && echo "| - | - | no open Dependabot PRs |" >> "$SUMMARY"

while read -r n sha ref; do
	[[ -z $n ]] && continue
	if ! ci_green "$sha"; then
		report "$n" waiting "CI has not passed on ${sha:0:7}"
		continue
	fi
	if [[ $ref != dependabot/go_modules/* ]]; then
		merge "$n" "$sha" "CI and the full release build passed"
		continue
	fi

	if ((BASE_READY == 0)); then
		VULNS_OK=1 CAPS_OK=1
		vulns . > "$TMP/base-vulns" || { VULNS_OK=0; say "::warning::govulncheck failed on main; vulnerability checks skipped this run"; }
		caps_json . > "$TMP/base-caps.json" || { CAPS_OK=0; say "::warning::capslock failed on main; every Go update takes the long wait this run"; }
		BASE_READY=1
	fi
	git fetch -q origin "refs/pull/$n/head"
	rm -rf "$TMP/head" && git worktree add -q --detach "$TMP/head" "$sha"

	fixed= added=
	if ((VULNS_OK)) && vulns "$TMP/head" > "$TMP/head-vulns"; then
		fixed=$(comm -23 "$TMP/base-vulns" "$TMP/head-vulns" | paste -sd, -)
		added=$(comm -13 "$TMP/base-vulns" "$TMP/head-vulns" | paste -sd, -)
	fi
	if [[ -n $fixed ]]; then
		merge "$n" "$sha" "fixes $fixed"
		git worktree remove --force "$TMP/head"
		continue
	fi
	if [[ -n $added ]]; then
		report "$n" waiting "would add known vulnerabilities $added"
		git worktree remove --force "$TMP/head"
		continue
	fi

	: > "$TMP/caps.txt"
	code=2 # 0 same, 1 different, 2 could not analyse
	if ((CAPS_OK)); then
		set +e
		(cd "$TMP/head" && "${ANALYSE[@]}" capslock -packages . -buildtags "$TAGS" -goos windows \
			-granularity package -output compare "$TMP/base-caps.json") > "$TMP/caps.txt"
		code=$?
		set -e
	fi
	git worktree remove --force "$TMP/head"
	new=$(grep 'has new capability' "$TMP/caps.txt" | sed 's/^Package \(.*\) has new capability \(.*\) compared to the baseline\.$/\1: \2/' | paste -sd';' - || true)
	if ((code == 2)); then new="could not analyse capabilities"; fi
	if [[ -z $new ]]; then
		merge "$n" "$sha" "no new capabilities, no new vulnerabilities"
		continue
	fi
	published=$(updated_deps "$sha" | newest_publish)
	age=$((($(date +%s) - published) / 86400))
	if ((age >= CAP_WAIT_DAYS)); then
		merge "$n" "$sha" "new capabilities ($new), but $age days public with no report"
	else
		report "$n" waiting "new capabilities ($new); merges once $CAP_WAIT_DAYS days public ($age so far)"
	fi
done <<<"$prs"

echo "merged=$MERGED" >> "${GITHUB_OUTPUT:-/dev/null}"
