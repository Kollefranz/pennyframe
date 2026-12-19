#!/usr/bin/env bash
# Helpers for .github/workflows/autopatch.yml. Run from the repo root. Decisions go to stderr.
#
#   toolchain   Raise the go directive in go.mod to the newest patch release of the same Go minor.
#               Prints "go <version>" when it changed go.mod.
#   retracted   Move every module whose version its author retracted (a bad publish) to the newest
#               version that isn't retracted and is at least COOLDOWN_DAYS old. Prints one line
#               per module moved. Needs go.
#   plan        Print the next patch version if main should be released now, else nothing:
#                 - every commit since the last tag is housekeeping (chore, ci, docs, test, style,
#                   build): feat and fix commits wait for a person to pick the version, and
#                 - go.mod or go.sum changed, so the shipped binary differs, and
#                 - URGENT=1 (security fix, retraction, Go patch release), or the last release is
#                   at least RELEASE_EVERY_DAYS old: routine updates ship in weekly batches.
set -euo pipefail

COOLDOWN_DAYS=${COOLDOWN_DAYS:-7}
RELEASE_EVERY_DAYS=${RELEASE_EVERY_DAYS:-7}

say() { echo "$*" >&2; }

toolchain() {
	local cur minor patch latest
	cur=$(sed -n 's/^go \([0-9][0-9.]*\)$/\1/p' go.mod)
	[[ $cur =~ ^([0-9]+\.[0-9]+)(\.([0-9]+))?$ ]] || { say "go directive '$cur' not understood"; return 0; }
	minor=${BASH_REMATCH[1]}
	patch=${BASH_REMATCH[3]:-0}
	latest=$(curl -fsSL 'https://go.dev/dl/?mode=json' |
		jq -r --arg p "go$minor." '[.[] | select(.stable) | .version | select(startswith($p))] | first // empty')
	latest=${latest#go}
	if [[ -z $latest ]]; then
		say "::warning::Go $minor is no longer supported and gets no security fixes; move go.mod to a newer Go by hand."
		return 0
	fi
	if (( ${latest##*.} > patch )); then
		sed -i.bak "s/^go $cur\$/go $latest/" go.mod && rm -f go.mod.bak
		say "go.mod: go $cur -> $latest"
		echo "go $latest"
	else
		say "Go $cur is the newest $minor patch release."
	fi
}

# Newest version of a module that is released (no pre-release), not retracted, and old enough.
safe_version() {
	local path=$1 cutoff v t
	cutoff=$(date -u -d "$COOLDOWN_DAYS days ago" +%Y-%m-%dT%H:%M:%SZ)
	# -versions leaves out retracted versions.
	for v in $(go list -m -versions -f '{{range .Versions}}{{.}} {{end}}' "$path" | tr ' ' '\n' | grep -v -- - | sort -rV); do
		t=$(go list -m -f '{{.Time.UTC.Format "2006-01-02T15:04:05Z"}}' "$path@$v")
		if [[ $t < $cutoff ]]; then
			echo "$v"
			return 0
		fi
	done
}

retracted() {
	local bad m path from to
	bad=$(go list -m -retracted -f '{{if .Retracted}}{{.Path}}@{{.Version}}{{end}}' all | sed '/^$/d')
	if [[ -z $bad ]]; then
		say "No dependency is on a retracted version."
		return 0
	fi
	for m in $bad; do
		path=${m%@*} from=${m##*@}
		to=$(safe_version "$path")
		if [[ -z $to ]]; then
			say "::error::$path $from was retracted and no other version is $COOLDOWN_DAYS days old yet."
			return 1
		fi
		go get "$path@$to"
		say "$path: $from was retracted -> $to"
		echo "$path $from -> $to"
	done
	go mod tidy
}

plan() {
	local last subjects blocking runtime age
	last=$(git describe --tags --abbrev=0 --match 'v[0-9]*.[0-9]*.[0-9]*' 2>/dev/null) || {
		say "No release tag yet; the first release is made by hand."
		return 0
	}
	subjects=$(git log --format=%s "$last..HEAD")
	if [[ -z $subjects ]]; then
		say "Nothing since $last."
		return 0
	fi
	blocking=$(grep -Ev '^(chore|ci|docs|test|style|build)(\([^)]*\))?: ' <<<"$subjects" || true)
	if [[ -n $blocking ]]; then
		say "::warning::Unreleased changes since $last need a release by hand, so dependency updates are not being shipped. Tag a release to ship them:"
		sed 's/^/  - /' <<<"$blocking" >&2
		return 0
	fi
	runtime=$(git diff --name-only "$last" HEAD -- go.mod go.sum)
	if [[ -z $runtime ]]; then
		say "Only housekeeping since $last and the Go dependencies are unchanged; nothing to ship."
		return 0
	fi
	age=$(( ($(date +%s) - $(git for-each-ref --format='%(creatordate:unix)' "refs/tags/$last")) / 86400 ))
	if [[ ${URGENT:-0} != 1 ]] && (( age < RELEASE_EVERY_DAYS )); then
		say "Dependency updates are waiting; $last is $age days old, so they ship in the weekly batch."
		return 0
	fi
	local major minor patch
	IFS=. read -r major minor patch <<<"${last#v}"
	say "Releasing v$major.$minor.$((patch + 1)) ($([[ ${URGENT:-0} == 1 ]] && echo urgent || echo "weekly batch")). Changes since $last:"
	sed 's/^/  - /' <<<"$subjects" >&2
	echo "$major.$minor.$((patch + 1))"
}

case ${1:-} in
toolchain | retracted | plan) "$1" ;;
*)
	say "usage: $0 toolchain|retracted|plan"
	exit 2
	;;
esac
