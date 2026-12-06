#!/usr/bin/env bash
set -euo pipefail
version=${1:?Snort version required}
case "$version" in
  3.13.2.0)
    test "$(git rev-parse HEAD)" = "fe29cbe7403acc0dd428065a69d8f29cc311c18e" || { echo "Unexpected source revision for compatibility patch" >&2; exit 1; }
    git apply --check /patches/3.13.2.0/tsc-compat.patch
    git apply /patches/3.13.2.0/tsc-compat.patch
    git diff --check
    ;;
  *) echo "No reviewed TSC compatibility patch policy for $version; review upstream fixes before upgrading" >&2; exit 1 ;;
esac
