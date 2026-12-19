#!/usr/bin/env bash
# Helpers for .github/workflows/autopatch.yml. Run from the repo root. Decisions go to stderr.
# The repo runs unattended, so every rule has to settle itself; none waits for a person.
#
#   toolchain   Move go.mod to the newest patch release of its Go minor. When that minor is out of
#               support, move to the oldest supported minor instead. Prints "go <version>" if changed.
#   retracted   Move every module whose author retracted its version (a bad publish) to the newest
#               version that isn't retracted and is at least COOLDOWN_DAYS old. Prints one line per
#               module moved; one with no such version yet is left for the next run. Needs go.
#   vulns DIR   Known vulnerabilities the shipped (Windows desktop) build calls, one OSV id per line.
#   plan        Print the version to release now, or nothing:
#                 - something that ships changed since the last tag (code, go.mod, go.sum, the
#                   build scripts; not workflows, docs, manifests or tests), and
#                 - URGENT=1 (security fix, retraction, Go update), or the last release is at least
#                   RELEASE_EVERY_DAYS old: routine updates ship in weekly batches.
#               The version follows the commits: a feat bumps the minor, anything else the patch.
set -euo pipefail

COOLDOWN_DAYS=${COOLDOWN_DAYS:-7}
RELEASE_EVERY_DAYS=${RELEASE_EVERY_DAYS:-7}

say() { echo "$*" >&2; }

toolchain() {
	local cur minor patch latest supported
	cur=$(sed -n 's/^go \([0-9][0-9.]*\)$/\1/p' go.mod)
	[[ $cur =~ ^([0-9]+\.[0-9]+)(\.([0-9]+))?$ ]] || { say "go directive '$cur' not understood"; return 0; }
	minor=${BASH_REMATCH[1]}
	patch=${BASH_REMATCH[3]:-0}
	# Without include=all the list holds only supported, stable releases, newest first. No jq: this
	# runs on Windows runners too.
	supported=$(curl -fsSL 'https://go.dev/dl/?mode=json' |
		grep -oE '"version": *"go[0-9]+\.[0-9]+(\.[0-9]+)?"' | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' || true)
	latest=$(grep -m1 "^$minor\." <<<"$supported" || true)
	if [[ -z $latest ]]; then
		# Newest first, so the last line is the oldest supported minor: the smallest step forward.
		latest=$(tail -1 <<<"$supported")
		[[ -n $latest ]] || { say "::warning::Could not read the list of Go releases."; return 0; }
		say "Go $minor is out of support; moving to Go $latest."
	elif (( ${latest##*.} <= patch )); then
		say "Go $cur is the newest $minor patch release."
		return 0
	fi
	sed -i.bak "s/^go $cur\$/go $latest/" go.mod && rm -f go.mod.bak
	say "go.mod: go $cur -> $latest"
	echo "go $latest"
}

# Newest version of a module that is released (no pre-release), not retracted, and old enough.
safe_version() {
	local path=$1 cutoff v t
	cutoff=$(date -u -d "$COOLDOWN_DAYS days ago" +%Y-%m-%dT%H:%M:%SZ)
	# -versions leaves out retracted versions.
	for v in $(GOFLAGS=-mod=mod go list -m -versions -f '{{range .Versions}}{{.}} {{end}}' "$path" | tr ' ' '\n' | grep -v -- - | sort -rV); do
		t=$(GOFLAGS=-mod=mod go list -m -f '{{.Time.UTC.Format "2006-01-02T15:04:05Z"}}' "$path@$v")
		if [[ $t < $cutoff ]]; then
			echo "$v"
			return 0
		fi
	done
}

retracted() {
	local bad m path from to moved=0
	TMPDIR_RETRACT=$(mktemp -d)
	# Reading retractions fetches newer go.mod files, which go.sum doesn't cover: allow that with
	# -mod=mod and put go.mod and go.sum back afterwards, so only real moves change them.
	cp go.mod "$TMPDIR_RETRACT/go.mod" && cp go.sum "$TMPDIR_RETRACT/go.sum"
	bad=$(GOFLAGS=-mod=mod go list -m -retracted -f '{{if .Retracted}}{{.Path}}@{{.Version}}{{end}}' all | sed '/^$/d')
	cp "$TMPDIR_RETRACT/go.mod" go.mod && cp "$TMPDIR_RETRACT/go.sum" go.sum
	if [[ -z $bad ]]; then
		say "No dependency is on a retracted version."
		return 0
	fi
	for m in $bad; do
		path=${m%@*} from=${m##*@}
		to=$(safe_version "$path")
		if [[ -z $to ]]; then
			say "::warning::$path $from was retracted, and no other version is $COOLDOWN_DAYS days old yet; trying again next run."
			continue
		fi
		GOFLAGS=-mod=mod go get "$path@$to"
		say "$path: $from was retracted -> $to"
		echo "$path $from -> $to"
		moved=1
	done
	if ((moved)); then go mod tidy; fi
}

vulns() {
	(cd "${1:-.}" && GOOS=windows CGO_ENABLED=0 govulncheck -format json -tags desktop,production ./...) |
		jq -r 'select(.finding) | select(.finding.trace[0].function) | .finding.osv' | sort -u
}

plan() {
	local last shipped subjects age major minor patch next
	last=$(git describe --tags --abbrev=0 --match 'v[0-9]*.[0-9]*.[0-9]*' 2>/dev/null) || {
		say "No release tag yet; the first release is made by hand."
		return 0
	}
	shipped=$(git diff --name-only "$last" HEAD -- . ':!.github' ':!docs' ':!bucket' ':!Casks' \
		':!*.md' ':!*_test.go' ':!scripts/autopatch.sh' ':!scripts/depgate.sh')
	if [[ -z $shipped ]]; then
		say "Nothing that ships has changed since $last."
		return 0
	fi
	age=$(( ($(date +%s) - $(git for-each-ref --format='%(creatordate:unix)' "refs/tags/$last")) / 86400 ))
	if [[ ${URGENT:-0} != 1 ]] && (( age < RELEASE_EVERY_DAYS )); then
		say "Changes are waiting; $last is $age days old, so they ship in the weekly batch."
		return 0
	fi
	subjects=$(git log --format=%s "$last..HEAD")
	IFS=. read -r major minor patch <<<"${last#v}"
	if grep -Eq '^feat(\([^)]*\))?!?: |^[a-z]+(\([^)]*\))?!: ' <<<"$subjects"; then
		next=$major.$((minor + 1)).0
	else
		next=$major.$minor.$((patch + 1))
	fi
	say "Releasing v$next ($([[ ${URGENT:-0} == 1 ]] && echo urgent || echo "weekly batch")). Since $last:"
	sed 's/^/  - /' <<<"$subjects" >&2
	echo "$next"
}

case ${1:-} in
toolchain | retracted | plan) "$1" ;;
vulns) vulns "${2:-.}" ;;
*)
	say "usage: $0 toolchain|retracted|vulns DIR|plan"
	exit 2
	;;
esac
