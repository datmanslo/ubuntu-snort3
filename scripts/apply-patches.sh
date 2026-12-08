#!/usr/bin/env bash
set -euo pipefail
version=${1:?Snort version required}
revision=$(git rev-parse HEAD)
echo "Checking compatibility patches for Snort $version ($revision)"
# Apply independently by file so upstream fixes in one file do not block
# compatible fixes in the remaining files. Conflicts are reported and the
# upstream implementation is tested unchanged for that file.
patch=/patches/3.13.2.0/tsc-compat.patch
test -s "$patch"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
awk -v dir="$tmp" '/^diff --git / { n++; file=sprintf("%s/%03d.patch",dir,n) } n { print > file }' "$patch"
shopt -s nullglob
parts=("$tmp"/*.patch)
test "${#parts[@]}" -gt 0
for part in "${parts[@]}"; do
    name=$(head -n 1 "$part")
    if git apply --check --reverse "$part"; then
        echo "Already incorporated upstream: $name"
    elif git apply --check "$part"; then
        git apply "$part"
        echo "Applied: $name"
    else
        echo "::warning::Compatibility patch conflict for $version ($revision): $name; testing upstream implementation unchanged" >&2
    fi
done
git diff --check
