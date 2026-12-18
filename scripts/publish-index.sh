#!/bin/bash
set -euo pipefail
channel=$1
[[ "$channel" == apt-testing || "$channel" == apt-stable ]]
export GH_REPO=$GITHUB_REPOSITORY
base="https://github.com/$GH_REPO/releases/download/$channel"

# Authenticate the index before uploading any of its packages.
index="$channel/Packages"
gpgv --keyring "$PWD/snort3.gpg" "$channel/InRelease"
grep -E "^ $(sha256sum "$index" | cut -d' ' -f1) +$(stat -c %s "$index") Packages$" "$channel/InRelease"
if ! gh release view "$channel" --json isPrerelease,assets > channel.json; then
  gh release create "$channel" --target "$GITHUB_SHA" --prerelease --latest=false \
    --notes "Signed Snort 3 and LibDAQ packages for Ubuntu 26.04 amd64 and arm64"
  gh release view "$channel" --json isPrerelease,assets > channel.json
fi
jq -e .isPrerelease channel.json

# Keep versioned files available for clients with cached indexes. Never
# overwrite a dependency. A changed binary requires a new package revision.
for path in pool/*.deb; do
  file=${path##*/}
  digest=$(sha256sum "$path" | cut -d' ' -f1)
  awk -v name="$channel/$file" -v digest="$digest" '
    BEGIN { RS=""; FS="\n" }
    {
      f=h=0
      for (i=1; i<=NF; i++) {
        if ($i == "Filename: " name) f=1
        if ($i == "SHA256: " digest) h=1
      }
      if (f && h) found++
    }
    END { exit found != 1 }
  ' "$index"
  if ! jq -e --arg file "$file" 'any(.assets[]; .name == $file)' channel.json >/dev/null; then
    gh release upload "$channel" "$path"
  fi
  curl -fsSL --retry 4 --retry-all-errors "$base/$file" -o check.deb
  cmp "$path" check.deb
done

# Publish the signed metadata last, once all package URLs work.
for path in snort3.gpg "$index" "$channel/InRelease"; do
  file=${path##*/}
  digest="sha256:$(sha256sum "$path" | cut -d' ' -f1)"
  if ! jq -e --arg file "$file" --arg hash "$digest" 'any(.assets[]; .name == $file and .digest == $hash)' channel.json >/dev/null; then
    gh release upload "$channel" --clobber "$path"
  fi
  curl -fsSL --retry 4 --retry-all-errors "$base/$file" -o "check-$file"
  cmp "$path" "check-$file"
done
