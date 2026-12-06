#!/bin/sh
set -eu
tag=$1
expected=${2:-}
if [ -n "$expected" ]; then
  case "$expected" in *[!0-9a-f]*) exit 1;; esac
  test "${#expected}" = 64
fi
case "$tag" in v[0-9]*-*) ;; *) exit 1;; esac
case "$tag" in *[!a-zA-Z0-9.-]*) exit 1;; esac
arch=$(dpkg --print-architecture)
case "$arch" in amd64|arm64) ;; *) exit 1;; esac
version=${tag#v}
base=https://github.com/datmanslo/libdaq-builder/releases/download/$tag
mkdir -p /packages
cd /packages
curl -fsSL --retry 3 "$base/SHA256SUMS" -o SHA256SUMS
if [ -n "$expected" ]; then
  printf "%s  SHA256SUMS\n" "$expected" | sha256sum -c -
fi
curl -fsSL --retry 3 "$base/build-info.txt" -o build-info.txt
for p in libdaq3 libdaq3-modules libdaq3-dev; do
  file=${p}_${version}_${arch}.deb
  curl -fsSL --retry 3 "$base/$file" -o "$file"
  grep -F "  $file" SHA256SUMS | sha256sum -c -
  test "$(dpkg-deb -f "$file" Architecture)" = "$arch"
  test "$(dpkg-deb -f "$file" Package)" = "$p"
  test "$(dpkg-deb -f "$file" Version)" = "1:$version"
done
grep -F '  build-info.txt' SHA256SUMS | sha256sum -c -
grep -Fx 'distro=ubuntu-26.04' build-info.txt
