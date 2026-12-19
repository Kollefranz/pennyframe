#!/usr/bin/env bash
# Helpers for .github/workflows/autopatch.yml. Run from the repo root.
#
#   scripts/autopatch.sh toolchain   Raise the go directive in go.mod to the newest patch release of
#                                    the same Go minor. Prints the new version, or nothing.
#   scripts/autopatch.sh plan        Print the next patch version if main should get an automatic
#                                    release, or nothing. Explains its decision on stderr.
#
# A patch release happens only when everything since the last tag is housekeeping (chore, ci,
# docs, test, style, build commits: Dependabot's and the release bot's included) and go.mod or
# go.sum changed, so the shipped binary is actually different. Anything else (feat, fix, ...)
# waits for a release by hand, because a person should pick that version number.
set -euo pipefail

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
		say "Go $minor is no longer a supported release; moving to a newer minor is a manual change."
		return 0
	fi
	if (( ${latest##*.} > patch )); then
		sed -i.bak "s/^go $cur\$/go $latest/" go.mod && rm -f go.mod.bak
		say "go.mod: go $cur -> $latest"
		echo "$latest"
	else
		say "Go $cur is the newest $minor patch release."
	fi
}

plan() {
	local last subjects blocking runtime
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
		say "Unreleased changes since $last need a release by hand (tag it to ship them):"
		sed 's/^/  - /' <<<"$blocking" >&2
		return 0
	fi
	runtime=$(git diff --name-only "$last" HEAD -- go.mod go.sum)
	if [[ -z $runtime ]]; then
		say "Only housekeeping since $last and the Go dependencies are unchanged; nothing to ship."
		return 0
	fi
	local v=${last#v} major minor patch
	IFS=. read -r major minor patch <<<"$v"
	say "Dependency updates since $last:"
	sed 's/^/  - /' <<<"$subjects" >&2
	echo "$major.$minor.$((patch + 1))"
}

case ${1:-} in
toolchain) toolchain ;;
plan) plan ;;
*)
	say "usage: $0 toolchain|plan"
	exit 2
	;;
esac
