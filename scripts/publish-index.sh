#!/bin/bash
set -euo pipefail
channel=$1
[[ "$channel" == apt-testing || "$channel" == apt-stable ]]
export GH_REPO=$GITHUB_REPOSITORY
gpgv --keyring "$PWD/snort3.gpg" InRelease
grep -E "^ $(sha256sum Packages | cut -d' ' -f1) +$(stat -c %s Packages) Packages$" InRelease
if gh release view "$channel" --json isPrerelease > channel.json; then
  jq -e .isPrerelease channel.json
  gh release upload "$channel" --clobber Packages snort3.gpg
  gh release upload "$channel" --clobber InRelease
else
  gh release create "$channel" --target "$GITHUB_SHA" --prerelease --latest=false --notes "Signed Snort3 package index for Ubuntu 26.04 amd64 and arm64" Packages snort3.gpg InRelease
fi
for asset in Packages snort3.gpg InRelease; do
  curl -fsSL --retry 4 --retry-all-errors "https://github.com/$GH_REPO/releases/download/$channel/$asset" -o "check-$asset"
  cmp "$asset" "check-$asset"
done
