#!/usr/bin/env bash
# Merge the pull request that follows an Aura release, from the maintainer's computer.
#
#   scripts/merge-update.sh <version>              # check, build, ask, fast-forward main
#   scripts/merge-update.sh <version> --no-build   # the same without `nix build` (the build job already ran it)
#
# Nothing the pull request says is trusted: the branch is checked against the signed manifest on the site,
# with the public key of `main` (never the branch's own copy). It must be exactly one commit on top of
# `origin/main`, by the workflow's bot or by Ordreth, and `sources.json` must be byte for byte what
# `update.sh` writes for the manifest's version and .deb hash. Anything else stops the script.
# Then it builds the branch (`result` links to it, to run it: rows N9 to N12 of Aura's QA list), asks you to
# type the version, and fast-forwards `main`. It never pushes: the last line prints the command.
# (The GitHub button writes a merge commit in the name of the account that pressed it: do not use it.)
set -euo pipefail
export LC_ALL=C

# minisign and jq come from nixpkgs when they are not installed.
if ! command -v minisign >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
  exec nix shell nixpkgs#minisign nixpkgs#jq -c "$0" "$@"
fi

die() { echo "merge-update: $*" >&2; exit 1; }

version=""
build=1
for a in "$@"; do
  case $a in
    --no-build) build=0 ;;
    -*) die "unknown option $a" ;;
    *) [[ -z $version ]] || die "one version only"; version=${a#v} ;;
  esac
done
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || { echo "usage: $0 <version> [--no-build]" >&2; exit 2; }

cd "$(dirname "$0")/.."
branch="update/aura-$version"
base="${AURA_UPDATES_URL:-https://ordreth.com/apps/aura/updates}"
proto='=https'
[[ -z ${AURA_UPDATES_URL:-} ]] || proto='=https,http' # a local test server; the signature still decides

if ! git diff --quiet || ! git diff --cached --quiet; then die "the working tree has changes: commit or stash them first"; fi
git fetch --quiet origin
[[ $(git rev-parse --abbrev-ref HEAD) == main ]] || die "not on main"
[[ $(git rev-parse main) == "$(git rev-parse origin/main)" ]] || die "main is not origin/main (pull or push first)"
git rev-parse --verify --quiet "origin/$branch" >/dev/null || die "origin/$branch does not exist"

echo "== 1. the branch is one commit on origin/main, by a known author"
[[ $(git rev-list --count "origin/main..origin/$branch") == 1 ]] || die "the branch is not exactly one commit"
git merge-base --is-ancestor origin/main "origin/$branch" || die "the branch is not based on origin/main (a fast-forward is impossible)"
author=$(git log -1 --format='%ae' "origin/$branch")
case $author in
  contact@ordreth.com | 41898282+github-actions\[bot\]@users.noreply.github.com) ;;
  *) die "the commit's author is $author, not the workflow's bot or Ordreth" ;;
esac
changed=$(git diff --name-only origin/main "origin/$branch")
[[ $changed == sources.json ]] || die "the branch changes more than sources.json: $changed"

echo "== 2. the signed manifest on the site names the same version and .deb"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
curl --fail --silent --show-error --location --proto "$proto" --max-filesize 65536 --output "$tmp/latest.json" "$base/latest.json"
curl --fail --silent --show-error --location --proto "$proto" --max-filesize 4096 --output "$tmp/latest.json.minisig" "$base/latest.json.minisig"
git show origin/main:aura-update.pub > "$tmp/key.pub"
grep -q PLACEHOLDER "$tmp/key.pub" && die "aura-update.pub is the placeholder"
minisign -V -q -p "$tmp/key.pub" -m "$tmp/latest.json" -x "$tmp/latest.json.minisig" || die "the manifest's signature does not verify"
grep -qx 'trusted comment: aura-update-manifest' "$tmp/latest.json.minisig" || die "the signature is not for the update manifest"
[[ $(jq -er .version "$tmp/latest.json") == "$version" ]] || die "the site's manifest is not for $version"
name=$(jq -er '.files["linux-x86_64-deb"].name' "$tmp/latest.json")
sha=$(jq -er '.files["linux-x86_64-deb"].sha256' "$tmp/latest.json")
[[ $name == "Aura_${version}_amd64.deb" ]] || die "unexpected file name: $name"
[[ $sha =~ ^[0-9a-f]{64}$ ]] || die "bad SHA-256 in the manifest: $sha"
printf '{\n  "version": "%s",\n  "sha256": "%s"\n}\n' "$version" "$sha" > "$tmp/sources.json"
git show "origin/$branch:sources.json" | cmp -s - "$tmp/sources.json" || die "sources.json on the branch is not what the signed manifest gives (version $version, sha256 $sha)"
echo "   version $version, sha256 $sha"

if [[ $build -eq 1 ]]; then
  echo "== 3. build the branch (result -> the build; run ./result/bin/aura-player now: rows N9 to N12)"
  git switch --quiet --detach "origin/$branch"
  trap 'git switch --quiet main; rm -rf -- "$tmp"' EXIT
  nix build .#aura -o result --print-build-logs
  git switch --quiet main
  trap 'rm -rf -- "$tmp"' EXIT
else
  echo "== 3. no build here (--no-build): run it yourself before pushing"
fi

printf 'Type %s to fast-forward main to origin/%s: ' "$version" "$branch" >&2
read -r answer </dev/tty || die "no terminal to ask on"
[[ $answer == "$version" ]] || die "not confirmed: main is unchanged"
git merge --ff-only "origin/$branch"
echo "== merged. Push it yourself (GitHub then marks the pull request as merged):"
echo "   git push origin main"
