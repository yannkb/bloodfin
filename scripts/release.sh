#!/bin/sh
# release.sh X.Y.Z: makes a release out of `dev`, on this Mac only: sets the version, tests, builds the disk image, moves
# `main` up to it and tags it. Publishing is up to you: it ends with the commands for that.
# It wants the proof that all scenarios and speed goals passed on this very commit, which the owner's test bench leaves in .git/bench.
set -eu
cd "$(dirname "$0")/.."
PATH="$HOME/.blood/bin:$PATH"

fail() { echo "release: $1" >&2; exit 1; }
new="${1:-}"
echo "$new" | grep -Eq '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' || fail "which version? Such as 0.2.0"
# Another certificate, even one of the same name, and everyone's Keychain asks again.
security find-identity -p codesigning | grep -q 'CC81C7E80D6943C9671F1E7114016479C616551A "Bloodfin"' || fail "the certificate that signs the releases is missing: import its backup, bloodfin-signing.p12"
[ "$(git branch --show-current)" = dev ] || fail "releases are made on dev"
[ -z "$(git status --porcelain)" ] || fail "there are changes that aren't committed"
git merge-base --is-ancestor main dev || fail "main has commits that dev lacks: merge it into dev first"
proof="$(git rev-parse --git-common-dir)/bench/$(git rev-parse HEAD)"
grep -qs "^$(git rev-parse HEAD) " "$proof" || fail "no proof that the scenarios and speed goals pass on $(git rev-parse --short HEAD): run prove.py of the test bench first"
cat "$proof"
last=$(git tag --list 'v*' --sort=-v:refname | head -1)
if [ -n "$last" ]; then
    [ "$(printf '%s\n' "${last#v}" "$new" | sort -V | tail -1)" = "$new" ] && [ "v$new" != "$last" ] || fail "$new isn't above ${last#v}"
fi

# The version stands in both. Unless all goes well they stay as they were.
trap 'git checkout -q -- package.blood src/state/api.blood' EXIT
sed -i '' "s/^    version: \".*\"$/    version: \"$new\"/" package.blood
sed -i '' "s/^pub const VERSION: str = \".*\"$/pub const VERSION: str = \"$new\"/" src/state/api.blood
grep -q "^    version: \"$new\"$" package.blood || fail "no version in package.blood"
grep -q "^pub const VERSION: str = \"$new\"$" src/state/api.blood || fail "no version in src/state/api.blood"
python3 scripts/mpv.py
blood check
blood test
scripts/bundle.sh --dmg
image="dist/Bloodfin-$new-arm64.dmg"
sources="dist/Bloodfin-$new-mpv-sources.tar"
python3 scripts/mpv.py --sources "$sources"

{
    if [ -n "$last" ]; then git log --reverse --format='- %s' --extended-regexp --grep='^(feat|fix|perf)(\(.*\))?!?:' "$last..dev"; else echo "The first release."; fi
    printf '\nHow to install it is in the [README](https://github.com/yannkb/bloodfin#install).\n\nSHA-256 of the disk image: `%s`\n' "$(shasum -a 256 "$image" | cut -d' ' -f1)"
    printf '\nThe app contains mpv and is as a whole under the GPL, version 3. Its source is that of this tag, and `%s` has the sources of mpv and its libraries.\n' "$(basename "$sources")"
} > dist/notes.md

git diff --quiet || git commit -q -m "build: release $new" -- package.blood src/state/api.blood
git fetch -q . dev:main
git tag -a "v$new" -m "Bloodfin $new"
echo
echo "v$new is ready on this Mac. Try $image, go over dist/notes.md, then:"
echo "    git push --atomic origin dev main v$new"
echo "    gh release create v$new $image $sources --verify-tag --title 'Bloodfin $new' --notes-file dist/notes.md"
