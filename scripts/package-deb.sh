#!/bin/bash
set -euo pipefail
arch=$1
snort=$2
daq=$3
ml=$4
test "$(dpkg --print-architecture)" = "$arch"
version="${snort#v}-1+ubuntu26.04.${GITHUB_RUN_NUMBER}"
dpkg --validate-version "$version"
mkdir -p packages
# Create candidate directory as the runner so cleanup does not require root.
mkdir -p packages/split-candidates
root=$(mktemp -d)
cid=$(docker create snort-validation:local)
trap 'docker rm -f "$cid" >/dev/null; rm -rf "$root"' EXIT
mkdir -p "$root/usr/local" "$root/DEBIAN"
docker cp "$cid:/usr/local/." "$root/usr/local/"
# DAQ is supplied by its own packages; retain the runtime lookup symlink.
test -L "$root/usr/local/lib/daq"
# Move the DAQ lookup link into the Debian multiarch library directory.
# DAQ modules themselves remain owned by the separate LibDAQ packages.
multiarch=$(dpkg-architecture -qDEB_HOST_MULTIARCH)
mkdir -p "$root/usr/lib/$multiarch"
test "$(readlink "$root/usr/local/lib/daq")" = "/usr/lib/$multiarch/daq"
# The target already is the canonical DAQ directory; do not install a self-link.
rm "$root/usr/local/lib/daq"
# Relocate packaged executables only; leave Docker image layout unchanged.
mkdir -p "$root/usr/bin"
cp -a "$root/usr/local/bin/." "$root/usr/bin/"
rm -rf "$root/usr/local/bin"
test -x "$root/usr/bin/snort"
# Move configuration into /etc; retain OpenAppID data at its existing path
# until the resource migration. Docker source layout is not modified.
mkdir -p "$root/etc/snort"
find "$root/usr/local/etc/snort" -maxdepth 1 -type f \( -name '*.lua' -o -name '*.rules' \) -exec mv -t "$root/etc/snort" -- {} +
test -s "$root/etc/snort/snort.lua"
test -s "$root/etc/snort/file_magic.rules"
# Rewrite explicit references in configuration only; resource paths stay intact.
find "$root/etc/snort" -type f -name '*.lua' -exec sed -i -E 's@/usr/local/etc/snort/([[:alnum:]_.-]+\.lua)@/etc/snort/\1@g' {} +
deps=$(docker run --rm --entrypoint sh snort-validation:local -ec 'dpkg-query -W -f="\${Package} (= \${Version})\n" libdaq3 libdaq3-modules')
# System libraries use Ubuntu security-update-compatible minimum versions.
system=$(docker run --rm --entrypoint sh snort-validation:local -ec '
  # Resolve actual installed providers from the linked ELF libraries.
  ldd /usr/local/bin/snort > /tmp/snort-package-ldd
  ! grep -q "not found" /tmp/snort-package-ldd
  {
    printf "%s\n" libc6 libstdc++6 libgcc-s1 libmnl0
    awk '\''$2 == "=>" && $3 ~ /^\/usr\/lib\// {print $3}'\'' /tmp/snort-package-ldd |
    while IFS= read -r lib; do
      owner=$(dpkg-query -S "$lib" 2>/dev/null || dpkg-query -S "$(readlink -f "$lib")")
      printf "%s\n" "$owner" | sed "s/: .*//"
    done
  } | sort -u > /tmp/snort-package-owners
  while IFS= read -r pkg; do
    case "$pkg" in libdaq3|libdaq3:*) continue;; esac
    status=$(dpkg-query -W -f="\${db:Status-Status}" "$pkg")
    test "$status" = installed
    ver=$(dpkg-query -W -f="\${Version}" "$pkg")
    test -n "$ver"
    dpkg --validate-version "$ver"
    name=$(dpkg-query -W -f="\${Package}" "$pkg")
    printf "%s (>= %s)\n" "$name" "$ver"
  done < /tmp/snort-package-owners
')
test -n "$system"
test -n "$deps"
# Derive ELF ABI dependencies in a disposable copy of the validated runtime.
shlibs=$(docker run --rm --entrypoint sh snort-validation:local -ec '
  apt-get update >&2
  apt-get install -y --no-install-recommends dpkg-dev binutils >&2
  mkdir -p /tmp/snort-shlibs/debian
  cd /tmp/snort-shlibs
  printf "%s\n" "Source: snort3" "Section: net" "Priority: optional" "Maintainer: Snort packaging <noreply@users.noreply.github.com>" "Standards-Version: 4.7.0" "" "Package: snort3" "Architecture: any" "Description: Snort runtime" > debian/control
  daqver=$(dpkg-query -W -f="\${Version}" libdaq3)
  printf "libdaq 3 libdaq3 (= %s)\n" "$daqver" > debian/shlibs.local
  dpkg-shlibdeps -O -l/usr/local/lib -e/usr/local/bin/snort
')
case "$shlibs" in
  shlibs:Depends=*) shlibs=${shlibs#shlibs:Depends=};;
  *) echo "Unexpected dpkg-shlibdeps output: $shlibs" >&2; exit 1;;
esac
test -n "$shlibs"
echo "dpkg-shlibdeps: $shlibs"
# Consolidate minimum versions without weakening exact DAQ pins.
# Preserve unfamiliar dependency syntax unchanged.
declare -A minimum=() exact=()
declare -a other=()
minimum_pattern='^([a-z0-9.+:-]+) \(>= ([^[:space:]]+)\)$'
exact_pattern='^([a-z0-9.+:-]+) \(= ([^[:space:]]+)\)$'
while IFS= read -r clause; do
  if [[ $clause =~ $minimum_pattern ]]; then
    pkg=${BASH_REMATCH[1]}
    ver=${BASH_REMATCH[2]}
    if [[ ! -v minimum[$pkg] ]] || dpkg --compare-versions "$ver" gt "${minimum[$pkg]}"; then
      minimum[$pkg]=$ver
    fi
  elif [[ $clause =~ $exact_pattern ]]; then
    pkg=${BASH_REMATCH[1]}
    ver=${BASH_REMATCH[2]}
    if [[ -v exact[$pkg] ]]; then test "${exact[$pkg]}" = "$ver"; fi
    exact[$pkg]=$ver
  else
    other+=("$clause")
  fi
done < <(printf '%s\n%s\n%s\n' "$deps" "$system" "$shlibs" |
  tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | awk 'NF')
depends=$(
  {
    for pkg in "${!exact[@]}"; do
      if [[ -v minimum[$pkg] ]]; then
        dpkg --compare-versions "${exact[$pkg]}" ge "${minimum[$pkg]}" || exit 1
      fi
      printf '%s (= %s)\n' "$pkg" "${exact[$pkg]}"
    done
    for pkg in "${!minimum[@]}"; do
      if [[ ! -v exact[$pkg] ]]; then printf '%s (>= %s)\n' "$pkg" "${minimum[$pkg]}"; fi
    done
    printf '%s\n' "${other[@]}"
  } | LC_ALL=C sort -u | awk 'NF' | paste -sd, -
)
test -n "$depends"
# Acceptance checkpoint:
# CI 85 (49352651218), 0a2e630: all six jobs passed; native debug inventory
# and purge passed both architectures. Lintian duplicate libstdc++ minimums
# addressed by constraint consolidation; native validation pending.
# CI 82 (49108323698), 29c85c81: push workflow successful.
# Replace fixed debug count with exact candidate/installed inventory comparison;
# native acceptance of this change pending.
# CI 81 (49102728940), ab977821: both native jobs failed after debug package install;
# legacy single-file assertion cannot handle eight paths. Validate every path and purge.
# CI 80 (49097201389), e538ada683164a58fbfd4a12b4e7b775a5554dd4:
# all six jobs passed; raw native logs confirm main executable stripping removed its Lintian error.
# Extend detached symbol preservation and stripping to seven remaining runtime ELF files.
# CI 79 (49091610430), 7075876bf51542a0bb00d7ce43087f380eda8acb:
# all six jobs passed; both native logs verify rule conffiles and clean lifecycle.
# Publication logs verify all six package checksums. Lintian still flags unstripped ELF.
# Strip the main executable after detached DWARF extraction; preserve its build ID.
# CI 78 (49075741219), 3dd3b50af080bbd20faf04bfa1e35c2a74b1e6eb:
# all six jobs passed; native extension relocation verified in both raw logs.
# Lintian reports residual local directories and two unregistered rule conffiles.
# Remove only empty local directories and register rule files; reject residual payload.
# CI 76 (49065680025), 3bf9ae19af117ffff3da36856911381c72536010:
# all six jobs passed; both native logs confirm internal DAQ discovery.
# Remaining local include resources and missing Debian changelogs addressed next.
# CI 71 (49033196013), c5269208bb9d0dc072ab7f9636183908ffa59478:
# native split lifecycle and all six jobs passed; Lintian header paths remain.
# Move development headers and update pkg-config includedir; validate natively.
# CI 70 (49027192562), a90da009533d2b5e09eb083d7f40f5de0b17ef89:
# all six jobs passed; both native builds and six published checksums passed.
# Remove redundant DAQ symlink from Debian payload; use canonical multiarch path.
# CI 74 (49055391550), 7b55d4a6b3112d7cbdbe8673c4ae9cc2e7c7c26c:
# all six jobs green; native split lifecycle and six published checksums passed.
# CI 75 (49060584712), c2102b45bf2d94b21f19eca6520af999cfe33e98:
# all six jobs passed; relocated OpenAppID and split lifecycle passed both arches;
# all six published package checksums verified. Lintian still reports local paths.
# Move internal DAQ modules and upstream man hierarchy; validate discovery.
# CI 73 (49050115118): both native builds failed in pkg-config sed; shell expanded $@.
# Escape the regex end anchor inside the double-quoted sed expression. Publication skipped.
# Default discovery and remaining library relocation still require validation.
# #40 / 48289748044: scheduled and manual unchanged-input skip.
# #41 / 48419372047: recovery decision fixtures; full recovery pending.
# #42 / 48438085345 / 13a75aa55094c4f1d323b57146722b69bba980c6:
# native amd64/arm64 version transition, conffiles, remove/purge/reinstall.
# Owner accepted phases 1-2 on 2026-12-10; remaining patch/cache/LibML and
# full recovery tests are nonblocking debt. Phase 3-5 gates remain.
# #43 / 48455043722 / f5a52fcb121c9c917e7c88b339d6272f6529346e:
# ABI dependency gate passed on native amd64 and arm64; publication passed.
# #45 / 48478160765 / c964ab4aeaab880c028699f638d70c96e2b335c4:
# both native builds failed: dpkg-deb rejects symlink staging root; publication skipped.
# #46 / 48485895067 / 8e793c48dff01b3505571015438fc6b62f714fff:
# real-directory assembly and native lifecycle passed on both architectures.
# #48 / 48637840816 / b89c4c3801d0f77d39a6b2024b5dc31f7c1ee04e:
# development candidate assembly passed on native amd64 and arm64.
# #49 / 48649313890 / 3b5020fcdd93862eef887251632a5d0d7871c500:
# both native builds installed split runtime and dev, then failed post-install assertion.
# Correct literal quote characters in dpkg-query format; rerun native gates.
# CI 51 (48670595611), fa081e8078544f674a7e3f9fb8005e82f8b74d01:
# native amd64/arm64 split install and purge passed; runner cleanup failed.
# CI 52 (48677101953), 3f247e46f890f8383c1dd93960c775fdf90d6a6c:
# both native split install/purge and cleanup passed; all six jobs green.
# CI 53 (48696715160), 082c20f4e7eb3c74594a000a03f4d9781f66c394:
# all six jobs passed; native split tests and published dev checksums passed.
# CI 54 (48704418240), 8ca779a9c58dfcd6618196464ce3867e5e8bafbf:
# native split lifecycle and published runtime/dev checksums passed both arches.
# CI 56 (48726884180), 03cc66e2d2fe9a759215c88d09788bcd91492aaf:
# all six jobs green; native debug install/purge passed amd64 and arm64.
# CI 57 (48734838761), 0592f91b73e5ce5882c82da2648f07ae58908d69:
# all six jobs green; native split/debug lifecycle and published debug checksums passed both arches.
# CI 58 (48761924610), 9805fae00f0a7238dd0b791da93d5f5415928262:
# all six jobs green; native Lintian baseline collected on both arches.
# CI 59 (48790239152), 1609e6e2bb8ad39c8f6a28e207b5a03adcdc8426:
# all six jobs green; native split lifecycle and release checksum logs passed both arches.
# CI 67 (49008802045), f85e9bdc0d1b34096cd3fe56e497da62334f90fb:
# both native builds and publication/promotion passed; six checksums verified.
# Owner authorized Debian filesystem migration without interim compatibility.
# CI 69 (49021127704): both native config tests failed on missing file_magic.rules
# and default DAQ discovery. Move companion rules and use verified DAQ directory.
# CI 68 (49017145991), 973701f4cf69308979a7c44212287a28eedfaaff:
# native executable relocation, lifecycle, six checksums and promotion passed.
# Next bounded migration: Lua configuration and explicit configuration test.
# CI 72 (49044640449), 2433b5a34f8a26bca7ae5891cb645ae52a287449:
# native header migration and split lifecycle passed both arches; six checksums verified.
# Strict Lintian and final compliant-package upgrade tests remain open.
cat > "$root/DEBIAN/control" <<EOF
Package: snort3
Version: $version
Architecture: $arch
Maintainer: datmanslo <47718948+datmanslo@users.noreply.github.com>
Section: net
Priority: optional
Depends: $depends
Description: Snort 3 network intrusion detection and prevention system
 Built and tested natively for Ubuntu 26.04.
EOF
printf 'activate-noawait ldconfig\n' > "$root/DEBIAN/triggers"
chmod 755 "$root/usr/bin/appid_detector_builder.sh"
mkdir -p "$root/usr/share/doc/snort3"
printf 'repository_commit=%s\nsnort_ref=%s\nlibdaq_release=%s\nlibml_commit=%s\narchitecture=%s\ndistro=ubuntu-26.04\nworkflow_run=%s\n' "$GITHUB_SHA" "$snort" "$daq" "$ml" "$arch" "$GITHUB_RUN_ID" > "$root/usr/share/doc/snort3/build-info.txt"
cp "$root/usr/share/doc/snort3/build-info.txt" "packages/build-info-$arch.txt"
# Preserve administrator-edited Lua configuration across upgrades and removal.
# Exclude generated version/build metadata and OpenAppID data.
find "$root/etc/snort" -maxdepth 1 -type f \( -name '*.lua' -o -name '*.rules' \) -printf '/etc/snort/%f\n' | LC_ALL=C sort > "$root/DEBIAN/conffiles"
test -s "$root/DEBIAN/conffiles"
# Use debhelper for payload checksums and final package assembly. Run on
# the native Ubuntu target, not the older GitHub runner distribution.
docker run --rm --entrypoint sh \
  -v "$root:/stage" -v "$PWD/packages:/out" \
  -e VERSION="$version" -e ARCH="$arch" snort-validation:local -ec '
  apt-get update
  apt-get install -y --no-install-recommends debhelper binutils
  mkdir -p /tmp/snort-debhelper/debian
  cd /tmp/snort-debhelper
  printf "%s\n" "Source: snort3" "Section: net" "Priority: optional" "Maintainer: Snort packaging <noreply@users.noreply.github.com>" "Build-Depends: debhelper-compat (= 13)" "" "Package: snort3" "Architecture: any" "Description: Snort runtime" > debian/control
  printf "snort3 (%s) unstable; urgency=medium\n\n  * Native build.\n\n -- Snort packaging <noreply@users.noreply.github.com>  Thu, 01 Jan 1970 00:00:00 +0000\n" "$VERSION" > debian/changelog
  # dpkg-deb rejects a symlink as the treewalk root. Preserve payload symlinks
  # and modes while staging into a real package directory.
  mkdir debian/snort3
  cp -a /stage/. debian/snort3/
  test ! -L debian/snort3
  # Record candidate development and debug payload paths for package splitting.
  find debian/snort3/usr/local -type f \
    \( -name "*.a" -o -name "*.h" -o -name "*.hpp" -o -name "*.pc" -o -name "*.debug" -o -name "*.cmake" \) -print | LC_ALL=C sort
  dh_md5sums -psnort3
  test -s debian/snort3/DEBIAN/md5sums
  (cd debian/snort3 && md5sum --quiet -c DEBIAN/md5sums)
  dh_builddeb -psnort3 --destdir=/out -- --root-owner-group
  test -s "/out/snort3_${VERSION}_${ARCH}.deb"
  # Build a non-published development candidate first; keep the production
  # runtime payload intact until the split and release gates are integrated.
  mkdir -p debian/snort3-dev/DEBIAN
  find debian/snort3/usr/local -type f \
    \( -name "*.a" -o -name "*.h" -o -name "*.hpp" -o -name "*.pc" -o -name "*.cmake" \) -print |
  while IFS= read -r file; do
    rel=${file#debian/snort3/}
    mkdir -p "debian/snort3-dev/$(dirname "$rel")"
    cp -a "$file" "debian/snort3-dev/$rel"
  done
  test -s debian/snort3-dev/usr/local/lib/pkgconfig/snort.pc
  printf "%s\n" "Package: snort3-dev" "Version: $VERSION" "Architecture: $ARCH" "Maintainer: Snort packaging <noreply@users.noreply.github.com>" "Section: libdevel" "Priority: optional" "Depends: snort3 (= $VERSION)" "Description: Snort development files" " Headers, static libraries and build metadata for Snort extensions." > debian/snort3-dev/DEBIAN/control
  dpkg-deb --root-owner-group -b debian/snort3-dev /tmp/snort3-dev.deb
  test "$(dpkg-deb -f /tmp/snort3-dev.deb Depends)" = "snort3 (= $VERSION)"
  dpkg-deb -c /tmp/snort3-dev.deb
  # Exercise the split in a disposable staging tree; production remains intact.
  cp -a debian/snort3 debian/snort3-split
  find debian/snort3-dev/usr/local -type f -print |
  while IFS= read -r file; do
    rel=${file#debian/snort3-dev/}
    cmp "$file" "debian/snort3-split/$rel"
    rm "debian/snort3-split/$rel"
    test ! -e "debian/snort3-split/$rel"
  done
  # Move development headers only after removing their original runtime copies.
  # Keep runtime Lua resources and library metadata unchanged in this step.
  mkdir -p debian/snort3-dev/usr/include
  cp -a debian/snort3-dev/usr/local/include/. debian/snort3-dev/usr/include/
  rm -rf debian/snort3-dev/usr/local/include
  test -d debian/snort3-dev/usr/include/snort
  find debian/snort3-dev/usr/local/lib/pkgconfig -name "*.pc" -type f -exec sed -i -e "s@^includedir=.*@includedir=/usr/include@" -e "s@/usr/local/include@/usr/include@g" {} +
  # Move development archives and pkg-config metadata after payload separation.
  triplet=$(dpkg-architecture -qDEB_HOST_MULTIARCH)
  devlib="debian/snort3-dev/usr/lib/$triplet"
  mkdir -p "$devlib"
  mv debian/snort3-dev/usr/local/lib/*.a "$devlib/"
  mv debian/snort3-dev/usr/local/lib/pkgconfig "$devlib/"
  find "$devlib/pkgconfig" -name "*.pc" -type f -exec sed -i -e "s@^prefix=/usr/local\$@prefix=/usr@" -e "s@^libdir=.*@libdir=/usr/lib/$triplet@" -e "s@/usr/local/lib@/usr/lib/$triplet@g" {} +
  test -s "$devlib/pkgconfig/snort.pc"
  test -s "$devlib/libapi_def.a"
  # Runtime LibML must follow its development metadata.
  mkdir -p "debian/snort3-split/usr/lib/$triplet"
  mv debian/snort3-split/usr/local/lib/libml.so "debian/snort3-split/usr/lib/$triplet/"
  # Move immutable OpenAppID resources out of the local administrator hierarchy.
  mkdir -p debian/snort3-split/usr/share/snort
  mv debian/snort3-split/usr/local/etc/snort/odp debian/snort3-split/usr/share/snort/
  test -s debian/snort3-split/usr/share/snort/odp/version.conf
  find debian/snort3-split/etc/snort -type f -name "*.lua" -exec sed -i "s@/usr/local/etc/snort/odp@/usr/share/snort/odp@g" {} +
  # Keep generated build metadata with the package documentation.
  mv debian/snort3-split/usr/local/etc/snort/version.txt debian/snort3-split/usr/share/doc/snort3/
  mv debian/snort3-split/usr/local/etc/snort/libdaq-build-info.txt debian/snort3-split/usr/share/doc/snort3/
  rmdir debian/snort3-split/usr/local/etc/snort debian/snort3-split/usr/local/etc
  # Move internal DAQ plugins without changing ownership of external LibDAQ modules.
  mkdir -p "debian/snort3-split/usr/lib/$triplet/snort"
  mv debian/snort3-split/usr/local/lib/snort/daq "debian/snort3-split/usr/lib/$triplet/snort/"
  test -s "debian/snort3-split/usr/lib/$triplet/snort/daq/daq_file.so"
  test -s "debian/snort3-split/usr/lib/$triplet/snort/daq/daq_hext.so"
  # Preserve remaining upstream extension sources at standard include paths.
  for rel in snort/lua/snort_plugin.lua snort/network_inspectors/appid/mp_data_bus.cc; do
    src="debian/snort3-split/usr/local/include/$rel"
    dst="debian/snort3-split/usr/include/$rel"
    test -f "$src"
    mkdir -p "$(dirname "$dst")"
    test ! -e "$dst"
    mv "$src" "$dst"
  done
  # Install Debian changelog for each binary package.
  for pkg in snort3 snort3-dev snort3-dbgsym; do
    stage="debian/$pkg"
    if test "$pkg" = snort3; then stage=debian/snort3-split; fi
    mkdir -p "$stage/usr/share/doc/$pkg"
    gzip -n -9 -c debian/changelog > "$stage/usr/share/doc/$pkg/changelog.Debian.gz"
  done
  # Preserve any upstream manual pages in the standard hierarchy.
  if test -d debian/snort3-split/usr/local/man; then
    mkdir -p debian/snort3-split/usr/share/man
    cp -a debian/snort3-split/usr/local/man/. debian/snort3-split/usr/share/man/
    rm -rf debian/snort3-split/usr/local/man
  fi


  # Remove empty directories left by the completed filesystem migration.
  for stage in debian/snort3-split debian/snort3-dev; do
    if test -d "$stage/usr/local"; then
      find "$stage/usr/local" -depth -type d -empty -delete
    fi
    test ! -e "$stage/usr/local"
  done
  dpkg-deb --root-owner-group -b debian/snort3-dev /tmp/snort3-dev.deb
  # Validate debug extraction independently before changing production ELF files.
  # Build-ID lookup is the standard debugger discovery mechanism.
  binary=debian/snort3-split/usr/bin/snort
  buildid=$(readelf -n "$binary" | awk "/Build ID:/ {print \$3; exit}")
  test -n "$buildid"
  case "$buildid" in *[!0-9a-f]*) exit 1;; esac
  prefix=$(printf "%s" "$buildid" | cut -c1-2)
  suffix=$(printf "%s" "$buildid" | cut -c3-)
  test -n "$suffix"
  debug="debian/snort3-dbgsym/usr/lib/debug/.build-id/$prefix/$suffix.debug"
  mkdir -p "$(dirname "$debug")" debian/snort3-dbgsym/DEBIAN
  objcopy --only-keep-debug "$binary" "$debug"
  test -s "$debug"
  test "$(readelf -n "$debug" | awk "/Build ID:/ {print \$3; exit}")" = "$buildid"
  readelf -SW "$debug" > /tmp/snort-debug-sections
  grep -Eq "[[:space:]]\\.debug_info[[:space:]]" /tmp/snort-debug-sections
  strip --strip-unneeded "$binary"
  test "$(readelf -n "$binary" | awk "/Build ID:/ {print \$3; exit}")" = "$buildid"
  readelf -SW "$binary" > /tmp/snort-runtime-sections
  if grep -Eq "[[:space:]]\\.debug_info[[:space:]]" /tmp/snort-runtime-sections; then exit 1; fi
  # Preserve detached symbols for the remaining runtime ELF payloads.
  for binary in debian/snort3-split/usr/bin/show_flows debian/snort3-split/usr/bin/snort2lua debian/snort3-split/usr/bin/u2boat debian/snort3-split/usr/bin/u2spewfoo "debian/snort3-split/usr/lib/$triplet/libml.so" "debian/snort3-split/usr/lib/$triplet/snort/daq/daq_file.so" "debian/snort3-split/usr/lib/$triplet/snort/daq/daq_hext.so"; do
    test -f "$binary"
    id=$(readelf -n "$binary" | awk "/Build ID:/ {print \$3; exit}")
    test -n "$id"
    case "$id" in *[!0-9a-f]*) exit 1;; esac
    p=$(printf "%s" "$id" | cut -c1-2)
    q=$(printf "%s" "$id" | cut -c3-)
    test -n "$q"
    detached="debian/snort3-dbgsym/usr/lib/debug/.build-id/$p/$q.debug"
    mkdir -p "$(dirname "$detached")"
    test ! -e "$detached"
    objcopy --only-keep-debug "$binary" "$detached"
    test -s "$detached"
    test "$(readelf -n "$detached" | awk "/Build ID:/ {print \$3; exit}")" = "$id"
    strip --strip-unneeded "$binary"
    test "$(readelf -n "$binary" | awk "/Build ID:/ {print \$3; exit}")" = "$id"
    readelf -SW "$binary" > /tmp/snort-runtime-sections
    if grep -Eq "[[:space:]]\\.debug_info[[:space:]]" /tmp/snort-runtime-sections; then exit 1; fi
    echo "Runtime ELF detached symbols and build ID verified: $ARCH $binary $id"
  done
  printf "%s\n" "Package: snort3-dbgsym" "Version: $VERSION" "Architecture: $ARCH" "Maintainer: Snort packaging <noreply@users.noreply.github.com>" "Section: debug" "Priority: optional" "Depends: snort3 (= $VERSION)" "Description: Snort runtime debug symbols" " Detached debugging information for the matching Snort runtime." > debian/snort3-dbgsym/DEBIAN/control
  dpkg-deb --root-owner-group -b debian/snort3-dbgsym /tmp/snort3-dbgsym.deb
  cp /tmp/snort3-dbgsym.deb /out/split-candidates/
  echo "Debug candidate build-ID and DWARF verified: $ARCH $buildid"
  rm debian/snort3-split/DEBIAN/md5sums
  (cd debian/snort3-split && find usr etc -type f -print0 | LC_ALL=C sort -z | xargs -0 md5sum > DEBIAN/md5sums)
  dpkg-deb --root-owner-group -b debian/snort3-split /tmp/snort3-split.deb
  test -d /out/split-candidates
  cp /tmp/snort3-split.deb /tmp/snort3-dev.deb /out/split-candidates/
  # Collect the native target Lintian baseline before enforcing a tag policy.
  # Tool execution failures are fatal; existing policy findings are reported
  # without treating this baseline as final Debian policy acceptance.
  apt-get install -y --no-install-recommends lintian
  lintian --version
  lintian --allow-root --fail-on none /tmp/snort3-split.deb /tmp/snort3-dev.deb /tmp/snort3-dbgsym.deb
  echo "Native Lintian baseline collected: $ARCH"
  echo "Development candidate assembly passed: $ARCH"
  echo "Debhelper package assembly passed: $ARCH"
'
# Fresh container: fetch and verify the same LibDAQ release before installing.
docker run --rm -v "$PWD/packages:/out:ro" -v "$PWD/scripts/fetch-daq.sh:/fetch-daq.sh:ro" -e DAQ="$daq" -e ARCH="$arch" -e LIBDAQ_CHECKSUM_SHA256="${LIBDAQ_CHECKSUM_SHA256:?}" "ubuntu:26.04${BASE_DIGEST:?}" sh -ec '
  test "$(dpkg --print-architecture)" = "$ARCH"
  case "$ARCH" in amd64) triplet=x86_64-linux-gnu;; arm64) triplet=aarch64-linux-gnu;; *) exit 1;; esac
  apt-get update
  apt-get install -y --no-install-recommends curl ca-certificates
  sh /fetch-daq.sh "$DAQ" "$LIBDAQ_CHECKSUM_SHA256"
  # Ubuntu minimal images exclude documentation via dpkg path-exclude.
  # Include our build provenance explicitly before strict verification.
  printf "%s\n" "path-include=/usr/share/doc/snort3/build-info.txt" > /etc/dpkg/dpkg.cfg.d/zz-snort-validation
  apt-get install -y --no-install-recommends /packages/libdaq3_*.deb /packages/libdaq3-modules_*.deb /out/snort3_*.deb
  test -s /usr/share/doc/snort3/build-info.txt
  test "$(command -v snort)" = /usr/bin/snort
  test ! -e /usr/local/bin/snort
  # Preserve diagnostic output and distinguish verification errors from mismatches.
  verification=$(dpkg -V snort3 2>&1) || { printf "%s\n" "$verification" >&2; exit 1; }
  if test -n "$verification"; then
    printf "Package verification reported:\n%s\n" "$verification" >&2
    exit 1
  fi
  snort --version
  snort --daq-dir "/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || case "$ARCH" in amd64) echo x86_64-linux-gnu;; arm64) echo aarch64-linux-gnu;; esac)/daq" --daq-list > /tmp/modules
  cat /tmp/modules
  for m in afpacket bpf dump fst nfq pcap savefile trace gwlb; do grep -E "^$m\\(" /tmp/modules; done
  ldd /usr/bin/snort > /tmp/ldd
  cat /tmp/ldd
  ! grep -q "not found" /tmp/ldd
  ! dpkg-query -W libdaq3-dev
  # Phase 3: exercise package lifecycle on the same native clean container.
  # Reinstall first to exercise maintainer scripts without changing dependencies.
  apt-get install -y --reinstall --no-install-recommends /out/snort3_*.deb
  snort --version
  # Verify every DAQ package independently, not merely one matching line.
  for pkg in libdaq3 libdaq3-modules; do
    test "$(dpkg-query -W -f="\${db:Status-Status}" "$pkg")" = installed
  done
  conf=/etc/snort/snort.lua
  test ! -e /usr/local/etc/snort/snort.lua
  snort -T --daq-dir "/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || case "$ARCH" in amd64) echo x86_64-linux-gnu;; arm64) echo aarch64-linux-gnu;; esac)/daq" -c "$conf"
  test -f "$conf"
  printf "\\n-- local administrator change\\n" >> "$conf"
  # Exercise a real dpkg version transition using an isolated older fixture.
  # The payload is identical; this tests version ordering and conffile handling,
  # not compatibility with a historical upstream Snort release.
  current=$(dpkg-query -W -f="\${Version}" snort3)
  older="0~$current"
  dpkg --compare-versions "$older" lt "$current"
  mkdir -p /tmp/snort-upgrade-fixture
  dpkg-deb -R /out/snort3_*.deb /tmp/snort-upgrade-fixture
  sed -i "s/^Version: .*/Version: $older/" /tmp/snort-upgrade-fixture/DEBIAN/control
  dpkg-deb --root-owner-group -b /tmp/snort-upgrade-fixture /tmp/snort-older.deb
  apt-get install -y --allow-downgrades --no-install-recommends /tmp/snort-older.deb
  test "$(dpkg-query -W -f="\${Version}" snort3)" = "$older"
  apt-get install -y --no-install-recommends /out/snort3_*.deb
  test "$(dpkg-query -W -f="\${Version}" snort3)" = "$current"
  grep -q "local administrator change" "$conf"
  snort --version
  echo "Native version-transition fixture passed: $ARCH"
  # Exercise preservation on reinstall before testing removal and purge.
  apt-get install -y --reinstall --no-install-recommends /out/snort3_*.deb
  grep -q "local administrator change" "$conf"
  snort --version
  apt-get remove -y snort3
  grep -q "local administrator change" "$conf"
  ! test -e /usr/bin/snort
  apt-get purge -y snort3
  ! test -e "$conf"
  if dpkg-query -W -f="\${db:Status-Status}" snort3 2>/dev/null | grep -Eq "^(installed|config-files)$"; then
    echo "Snort package was not fully purged" >&2
    exit 1
  fi
  # Verify removal did not remove separately managed DAQ runtime packages.
  for pkg in libdaq3 libdaq3-modules; do
    test "$(dpkg-query -W -f="\${db:Status-Status}" "$pkg")" = installed
  done
  apt-get install -y --no-install-recommends /out/snort3_*.deb
  snort --version
  snort --daq-dir "/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || case "$ARCH" in amd64) echo x86_64-linux-gnu;; arm64) echo aarch64-linux-gnu;; esac)/daq" --daq-list > /tmp/modules
  for m in afpacket bpf dump fst nfq pcap savefile trace gwlb; do grep -E "^$m\\(" /tmp/modules; done
  echo "Native package reinstall, remove, purge and fresh reinstall passed: $ARCH"
  apt-get install -y --reinstall --no-install-recommends /out/split-candidates/snort3-split.deb
  test ! -e /usr/lib/$triplet/pkgconfig/snort.pc
  snort --version
  apt-get install -y --no-install-recommends /out/split-candidates/snort3-dev.deb
  test -s /usr/lib/$triplet/pkgconfig/snort.pc
  test -d /usr/include/snort
  test -s "/usr/lib/$triplet/libapi_def.a"
  test -s "/usr/lib/$triplet/libml.so"
  ! test -e /usr/local/lib/libml.so
  ldd /usr/bin/snort > /tmp/split-ldd
  ! grep -q "not found" /tmp/split-ldd
  test ! -e /usr/local/include/snort/framework/module.h
  dev_version=$(dpkg-query -W -f="\${Version}" snort3-dev)
  printf "Development package version: %s; expected: %s\n" "$dev_version" "$current"
  test "$dev_version" = "$current"
  apt-get purge -y snort3-dev
  test ! -e /usr/include/snort/framework/module.h
  test ! -e /usr/lib/$triplet/pkgconfig/snort.pc
  snort --version
  # Exercise the actual production split runtime lifecycle, not only the monolith.
  snort --daq-dir "/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || case "$ARCH" in amd64) echo x86_64-linux-gnu;; arm64) echo aarch64-linux-gnu;; esac)/daq" --daq-list > /tmp/modules
  for m in afpacket bpf dump fst nfq pcap savefile trace gwlb; do grep -E "^$m\\(" /tmp/modules; done
  printf "\\n-- split runtime administrator change\\n" >> "$conf"
  apt-get remove -y snort3
  grep -q "split runtime administrator change" "$conf"
  ! test -e /usr/bin/snort
  apt-get purge -y snort3
  ! test -e "$conf"
  apt-get install -y --no-install-recommends /out/split-candidates/snort3-split.deb
  snort --version
  test ! -e /usr/lib/$triplet/pkgconfig/snort.pc
  apt-get install -y --no-install-recommends /out/split-candidates/snort3-dev.deb
  test -s /usr/lib/$triplet/pkgconfig/snort.pc
  test -d /usr/include/snort
  test ! -e /usr/local/include/snort/framework/module.h
  apt-get install -y --no-install-recommends /out/split-candidates/snort3-dbgsym.deb
  test "$(dpkg-query -W -f="\${Version}" snort3-dbgsym)" = "$current"
  dpkg -L snort3-dbgsym | grep -E "/[0-9a-f]+\\.debug$" > /tmp/snort-debug-files
  # Compare installed debug paths with the exact candidate payload.
  dpkg-deb --fsys-tarfile /out/split-candidates/snort3-dbgsym.deb |
    tar -tf - | grep -E "^\./usr/lib/debug/\.build-id/[0-9a-f]+/[0-9a-f]+\.debug$" |
    cut -c2- | LC_ALL=C sort > /tmp/snort-expected-debug-files
  test -s /tmp/snort-expected-debug-files
  LC_ALL=C sort /tmp/snort-debug-files > /tmp/snort-installed-debug-files
  cmp /tmp/snort-expected-debug-files /tmp/snort-installed-debug-files
  while IFS= read -r debug_file; do
    test -s "$debug_file"
  done < /tmp/snort-debug-files
  apt-get purge -y snort3-dbgsym
  while IFS= read -r debug_file; do
    test ! -e "$debug_file"
  done < /tmp/snort-debug-files
  snort --version
  echo "Native debug candidate install and purge passed: $ARCH"
  test -s /usr/share/snort/odp/version.conf
  test ! -e /usr/local/etc/snort/odp
  snort -T --daq-dir "/usr/lib/$triplet/daq" -c "$conf"
  echo "Native relocated OpenAppID resource and configuration validation passed: $ARCH"
  test ! -e /usr/local/lib/snort/daq
  test ! -e /usr/local/man
  snort --daq-dir "/usr/lib/$triplet/daq" --daq-dir "/usr/lib/$triplet/snort/daq" --daq-list > /tmp/all-daq-modules
  for m in afpacket bpf dump fst nfq pcap savefile trace gwlb file hext; do grep -E "^$m\\(" /tmp/all-daq-modules; done
  echo "Native relocated internal DAQ modules validated: $ARCH"
  for rel in snort/lua/snort_plugin.lua snort/network_inspectors/appid/mp_data_bus.cc; do
    test -s "/usr/include/$rel"
    test ! -e "/usr/local/include/$rel"
  done
  echo "Native extension resource relocation validated: $ARCH"
  dpkg-query -W -f="\${Conffiles}" snort3 > /tmp/snort-conffiles
  for rule in file_magic.rules sensitive_data.rules; do
    grep -F "/etc/snort/$rule " /tmp/snort-conffiles
  done
  echo "Native rule conffile registration validated: $ARCH"
  echo "Native production split clean lifecycle passed: $ARCH"
  echo "Native split candidate install and purge passed: $ARCH"
'
# Publish only the exact split candidates exercised above, not the monolith.
runtime="packages/snort3_${version}_${arch}.deb"
dev="packages/snort3-dev_${version}_${arch}.deb"
for pair in "snort3:snort3-split" "snort3-dev:snort3-dev" "snort3-dbgsym:snort3-dbgsym"; do
  name=${pair%%:*}
  candidate="packages/split-candidates/${pair#*:}.deb"
  test "$(dpkg-deb -f "$candidate" Package)" = "$name"
  test "$(dpkg-deb -f "$candidate" Version)" = "$version"
  test "$(dpkg-deb -f "$candidate" Architecture)" = "$arch"
done
test "$(dpkg-deb -f packages/split-candidates/snort3-dev.deb Depends)" = "snort3 (= $version)"
mv -f packages/split-candidates/snort3-split.deb "$runtime"
mv packages/split-candidates/snort3-dev.deb "$dev"
test "$(dpkg-deb -f packages/split-candidates/snort3-dbgsym.deb Depends)" = "snort3 (= $version)"
mv packages/split-candidates/snort3-dbgsym.deb "packages/snort3-dbgsym_${version}_${arch}.deb"
rmdir packages/split-candidates
echo "Validated split production artifacts ready: $arch"

exact_pattern='^([a-z0-9.+:-]+) \(= ([^[:space:]]+)\)
while IFS= read -r clause; do
  if [[ $clause =~ $minimum_pattern ]]; then
    pkg=${BASH_REMATCH[1]}
    ver=${BASH_REMATCH[2]}
    if [[ ! -v minimum[$pkg] ]] || dpkg --compare-versions "$ver" gt "${minimum[$pkg]}"; then
      minimum[$pkg]=$ver
    fi
  elif [[ $clause =~ $exact_pattern ]]; then
    pkg=${BASH_REMATCH[1]}
    ver=${BASH_REMATCH[2]}
    if [[ -v exact[$pkg] ]]; then test "${exact[$pkg]}" = "$ver"; fi
    exact[$pkg]=$ver
  else
    other+=("$clause")
  fi
done < <(printf '%s\n%s\n%s\n' "$deps" "$system" "$shlibs" |
  tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | awk 'NF')
depends=$(
  {
    for pkg in "${!exact[@]}"; do
      if [[ -v minimum[$pkg] ]]; then
        dpkg --compare-versions "${exact[$pkg]}" ge "${minimum[$pkg]}" || exit 1
      fi
      printf '%s (= %s)\n' "$pkg" "${exact[$pkg]}"
    done
    for pkg in "${!minimum[@]}"; do
      if [[ ! -v exact[$pkg] ]]; then printf '%s (>= %s)\n' "$pkg" "${minimum[$pkg]}"; fi
    done
    printf '%s\n' "${other[@]}"
  } | LC_ALL=C sort -u | awk 'NF' | paste -sd, -
)
test -n "$depends"
# Acceptance checkpoint:
# CI 82 (49108323698), 29c85c81: push workflow successful.
# Replace fixed debug count with exact candidate/installed inventory comparison;
# native acceptance of this change pending.
# CI 81 (49102728940), ab977821: both native jobs failed after debug package install;
# legacy single-file assertion cannot handle eight paths. Validate every path and purge.
# CI 80 (49097201389), e538ada683164a58fbfd4a12b4e7b775a5554dd4:
# all six jobs passed; raw native logs confirm main executable stripping removed its Lintian error.
# Extend detached symbol preservation and stripping to seven remaining runtime ELF files.
# CI 79 (49091610430), 7075876bf51542a0bb00d7ce43087f380eda8acb:
# all six jobs passed; both native logs verify rule conffiles and clean lifecycle.
# Publication logs verify all six package checksums. Lintian still flags unstripped ELF.
# Strip the main executable after detached DWARF extraction; preserve its build ID.
# CI 78 (49075741219), 3dd3b50af080bbd20faf04bfa1e35c2a74b1e6eb:
# all six jobs passed; native extension relocation verified in both raw logs.
# Lintian reports residual local directories and two unregistered rule conffiles.
# Remove only empty local directories and register rule files; reject residual payload.
# CI 76 (49065680025), 3bf9ae19af117ffff3da36856911381c72536010:
# all six jobs passed; both native logs confirm internal DAQ discovery.
# Remaining local include resources and missing Debian changelogs addressed next.
# CI 71 (49033196013), c5269208bb9d0dc072ab7f9636183908ffa59478:
# native split lifecycle and all six jobs passed; Lintian header paths remain.
# Move development headers and update pkg-config includedir; validate natively.
# CI 70 (49027192562), a90da009533d2b5e09eb083d7f40f5de0b17ef89:
# all six jobs passed; both native builds and six published checksums passed.
# Remove redundant DAQ symlink from Debian payload; use canonical multiarch path.
# CI 74 (49055391550), 7b55d4a6b3112d7cbdbe8673c4ae9cc2e7c7c26c:
# all six jobs green; native split lifecycle and six published checksums passed.
# CI 75 (49060584712), c2102b45bf2d94b21f19eca6520af999cfe33e98:
# all six jobs passed; relocated OpenAppID and split lifecycle passed both arches;
# all six published package checksums verified. Lintian still reports local paths.
# Move internal DAQ modules and upstream man hierarchy; validate discovery.
# CI 73 (49050115118): both native builds failed in pkg-config sed; shell expanded $@.
# Escape the regex end anchor inside the double-quoted sed expression. Publication skipped.
# Default discovery and remaining library relocation still require validation.
# #40 / 48289748044: scheduled and manual unchanged-input skip.
# #41 / 48419372047: recovery decision fixtures; full recovery pending.
# #42 / 48438085345 / 13a75aa55094c4f1d323b57146722b69bba980c6:
# native amd64/arm64 version transition, conffiles, remove/purge/reinstall.
# Owner accepted phases 1-2 on 2026-12-10; remaining patch/cache/LibML and
# full recovery tests are nonblocking debt. Phase 3-5 gates remain.
# #43 / 48455043722 / f5a52fcb121c9c917e7c88b339d6272f6529346e:
# ABI dependency gate passed on native amd64 and arm64; publication passed.
# #45 / 48478160765 / c964ab4aeaab880c028699f638d70c96e2b335c4:
# both native builds failed: dpkg-deb rejects symlink staging root; publication skipped.
# #46 / 48485895067 / 8e793c48dff01b3505571015438fc6b62f714fff:
# real-directory assembly and native lifecycle passed on both architectures.
# #48 / 48637840816 / b89c4c3801d0f77d39a6b2024b5dc31f7c1ee04e:
# development candidate assembly passed on native amd64 and arm64.
# #49 / 48649313890 / 3b5020fcdd93862eef887251632a5d0d7871c500:
# both native builds installed split runtime and dev, then failed post-install assertion.
# Correct literal quote characters in dpkg-query format; rerun native gates.
# CI 51 (48670595611), fa081e8078544f674a7e3f9fb8005e82f8b74d01:
# native amd64/arm64 split install and purge passed; runner cleanup failed.
# CI 52 (48677101953), 3f247e46f890f8383c1dd93960c775fdf90d6a6c:
# both native split install/purge and cleanup passed; all six jobs green.
# CI 53 (48696715160), 082c20f4e7eb3c74594a000a03f4d9781f66c394:
# all six jobs passed; native split tests and published dev checksums passed.
# CI 54 (48704418240), 8ca779a9c58dfcd6618196464ce3867e5e8bafbf:
# native split lifecycle and published runtime/dev checksums passed both arches.
# CI 56 (48726884180), 03cc66e2d2fe9a759215c88d09788bcd91492aaf:
# all six jobs green; native debug install/purge passed amd64 and arm64.
# CI 57 (48734838761), 0592f91b73e5ce5882c82da2648f07ae58908d69:
# all six jobs green; native split/debug lifecycle and published debug checksums passed both arches.
# CI 58 (48761924610), 9805fae00f0a7238dd0b791da93d5f5415928262:
# all six jobs green; native Lintian baseline collected on both arches.
# CI 59 (48790239152), 1609e6e2bb8ad39c8f6a28e207b5a03adcdc8426:
# all six jobs green; native split lifecycle and release checksum logs passed both arches.
# CI 67 (49008802045), f85e9bdc0d1b34096cd3fe56e497da62334f90fb:
# both native builds and publication/promotion passed; six checksums verified.
# Owner authorized Debian filesystem migration without interim compatibility.
# CI 69 (49021127704): both native config tests failed on missing file_magic.rules
# and default DAQ discovery. Move companion rules and use verified DAQ directory.
# CI 68 (49017145991), 973701f4cf69308979a7c44212287a28eedfaaff:
# native executable relocation, lifecycle, six checksums and promotion passed.
# Next bounded migration: Lua configuration and explicit configuration test.
# CI 72 (49044640449), 2433b5a34f8a26bca7ae5891cb645ae52a287449:
# native header migration and split lifecycle passed both arches; six checksums verified.
# Strict Lintian and final compliant-package upgrade tests remain open.
cat > "$root/DEBIAN/control" <<EOF
Package: snort3
Version: $version
Architecture: $arch
Maintainer: datmanslo <47718948+datmanslo@users.noreply.github.com>
Section: net
Priority: optional
Depends: $depends
Description: Snort 3 network intrusion detection and prevention system
 Built and tested natively for Ubuntu 26.04.
EOF
printf 'activate-noawait ldconfig\n' > "$root/DEBIAN/triggers"
chmod 755 "$root/usr/bin/appid_detector_builder.sh"
mkdir -p "$root/usr/share/doc/snort3"
printf 'repository_commit=%s\nsnort_ref=%s\nlibdaq_release=%s\nlibml_commit=%s\narchitecture=%s\ndistro=ubuntu-26.04\nworkflow_run=%s\n' "$GITHUB_SHA" "$snort" "$daq" "$ml" "$arch" "$GITHUB_RUN_ID" > "$root/usr/share/doc/snort3/build-info.txt"
cp "$root/usr/share/doc/snort3/build-info.txt" "packages/build-info-$arch.txt"
# Preserve administrator-edited Lua configuration across upgrades and removal.
# Exclude generated version/build metadata and OpenAppID data.
find "$root/etc/snort" -maxdepth 1 -type f \( -name '*.lua' -o -name '*.rules' \) -printf '/etc/snort/%f\n' | LC_ALL=C sort > "$root/DEBIAN/conffiles"
test -s "$root/DEBIAN/conffiles"
# Use debhelper for payload checksums and final package assembly. Run on
# the native Ubuntu target, not the older GitHub runner distribution.
docker run --rm --entrypoint sh \
  -v "$root:/stage" -v "$PWD/packages:/out" \
  -e VERSION="$version" -e ARCH="$arch" snort-validation:local -ec '
  apt-get update
  apt-get install -y --no-install-recommends debhelper binutils
  mkdir -p /tmp/snort-debhelper/debian
  cd /tmp/snort-debhelper
  printf "%s\n" "Source: snort3" "Section: net" "Priority: optional" "Maintainer: Snort packaging <noreply@users.noreply.github.com>" "Build-Depends: debhelper-compat (= 13)" "" "Package: snort3" "Architecture: any" "Description: Snort runtime" > debian/control
  printf "snort3 (%s) unstable; urgency=medium\n\n  * Native build.\n\n -- Snort packaging <noreply@users.noreply.github.com>  Thu, 01 Jan 1970 00:00:00 +0000\n" "$VERSION" > debian/changelog
  # dpkg-deb rejects a symlink as the treewalk root. Preserve payload symlinks
  # and modes while staging into a real package directory.
  mkdir debian/snort3
  cp -a /stage/. debian/snort3/
  test ! -L debian/snort3
  # Record candidate development and debug payload paths for package splitting.
  find debian/snort3/usr/local -type f \
    \( -name "*.a" -o -name "*.h" -o -name "*.hpp" -o -name "*.pc" -o -name "*.debug" -o -name "*.cmake" \) -print | LC_ALL=C sort
  dh_md5sums -psnort3
  test -s debian/snort3/DEBIAN/md5sums
  (cd debian/snort3 && md5sum --quiet -c DEBIAN/md5sums)
  dh_builddeb -psnort3 --destdir=/out -- --root-owner-group
  test -s "/out/snort3_${VERSION}_${ARCH}.deb"
  # Build a non-published development candidate first; keep the production
  # runtime payload intact until the split and release gates are integrated.
  mkdir -p debian/snort3-dev/DEBIAN
  find debian/snort3/usr/local -type f \
    \( -name "*.a" -o -name "*.h" -o -name "*.hpp" -o -name "*.pc" -o -name "*.cmake" \) -print |
  while IFS= read -r file; do
    rel=${file#debian/snort3/}
    mkdir -p "debian/snort3-dev/$(dirname "$rel")"
    cp -a "$file" "debian/snort3-dev/$rel"
  done
  test -s debian/snort3-dev/usr/local/lib/pkgconfig/snort.pc
  printf "%s\n" "Package: snort3-dev" "Version: $VERSION" "Architecture: $ARCH" "Maintainer: Snort packaging <noreply@users.noreply.github.com>" "Section: libdevel" "Priority: optional" "Depends: snort3 (= $VERSION)" "Description: Snort development files" " Headers, static libraries and build metadata for Snort extensions." > debian/snort3-dev/DEBIAN/control
  dpkg-deb --root-owner-group -b debian/snort3-dev /tmp/snort3-dev.deb
  test "$(dpkg-deb -f /tmp/snort3-dev.deb Depends)" = "snort3 (= $VERSION)"
  dpkg-deb -c /tmp/snort3-dev.deb
  # Exercise the split in a disposable staging tree; production remains intact.
  cp -a debian/snort3 debian/snort3-split
  find debian/snort3-dev/usr/local -type f -print |
  while IFS= read -r file; do
    rel=${file#debian/snort3-dev/}
    cmp "$file" "debian/snort3-split/$rel"
    rm "debian/snort3-split/$rel"
    test ! -e "debian/snort3-split/$rel"
  done
  # Move development headers only after removing their original runtime copies.
  # Keep runtime Lua resources and library metadata unchanged in this step.
  mkdir -p debian/snort3-dev/usr/include
  cp -a debian/snort3-dev/usr/local/include/. debian/snort3-dev/usr/include/
  rm -rf debian/snort3-dev/usr/local/include
  test -d debian/snort3-dev/usr/include/snort
  find debian/snort3-dev/usr/local/lib/pkgconfig -name "*.pc" -type f -exec sed -i -e "s@^includedir=.*@includedir=/usr/include@" -e "s@/usr/local/include@/usr/include@g" {} +
  # Move development archives and pkg-config metadata after payload separation.
  triplet=$(dpkg-architecture -qDEB_HOST_MULTIARCH)
  devlib="debian/snort3-dev/usr/lib/$triplet"
  mkdir -p "$devlib"
  mv debian/snort3-dev/usr/local/lib/*.a "$devlib/"
  mv debian/snort3-dev/usr/local/lib/pkgconfig "$devlib/"
  find "$devlib/pkgconfig" -name "*.pc" -type f -exec sed -i -e "s@^prefix=/usr/local\$@prefix=/usr@" -e "s@^libdir=.*@libdir=/usr/lib/$triplet@" -e "s@/usr/local/lib@/usr/lib/$triplet@g" {} +
  test -s "$devlib/pkgconfig/snort.pc"
  test -s "$devlib/libapi_def.a"
  # Runtime LibML must follow its development metadata.
  mkdir -p "debian/snort3-split/usr/lib/$triplet"
  mv debian/snort3-split/usr/local/lib/libml.so "debian/snort3-split/usr/lib/$triplet/"
  # Move immutable OpenAppID resources out of the local administrator hierarchy.
  mkdir -p debian/snort3-split/usr/share/snort
  mv debian/snort3-split/usr/local/etc/snort/odp debian/snort3-split/usr/share/snort/
  test -s debian/snort3-split/usr/share/snort/odp/version.conf
  find debian/snort3-split/etc/snort -type f -name "*.lua" -exec sed -i "s@/usr/local/etc/snort/odp@/usr/share/snort/odp@g" {} +
  # Keep generated build metadata with the package documentation.
  mv debian/snort3-split/usr/local/etc/snort/version.txt debian/snort3-split/usr/share/doc/snort3/
  mv debian/snort3-split/usr/local/etc/snort/libdaq-build-info.txt debian/snort3-split/usr/share/doc/snort3/
  rmdir debian/snort3-split/usr/local/etc/snort debian/snort3-split/usr/local/etc
  # Move internal DAQ plugins without changing ownership of external LibDAQ modules.
  mkdir -p "debian/snort3-split/usr/lib/$triplet/snort"
  mv debian/snort3-split/usr/local/lib/snort/daq "debian/snort3-split/usr/lib/$triplet/snort/"
  test -s "debian/snort3-split/usr/lib/$triplet/snort/daq/daq_file.so"
  test -s "debian/snort3-split/usr/lib/$triplet/snort/daq/daq_hext.so"
  # Preserve remaining upstream extension sources at standard include paths.
  for rel in snort/lua/snort_plugin.lua snort/network_inspectors/appid/mp_data_bus.cc; do
    src="debian/snort3-split/usr/local/include/$rel"
    dst="debian/snort3-split/usr/include/$rel"
    test -f "$src"
    mkdir -p "$(dirname "$dst")"
    test ! -e "$dst"
    mv "$src" "$dst"
  done
  # Install Debian changelog for each binary package.
  for pkg in snort3 snort3-dev snort3-dbgsym; do
    stage="debian/$pkg"
    if test "$pkg" = snort3; then stage=debian/snort3-split; fi
    mkdir -p "$stage/usr/share/doc/$pkg"
    gzip -n -9 -c debian/changelog > "$stage/usr/share/doc/$pkg/changelog.Debian.gz"
  done
  # Preserve any upstream manual pages in the standard hierarchy.
  if test -d debian/snort3-split/usr/local/man; then
    mkdir -p debian/snort3-split/usr/share/man
    cp -a debian/snort3-split/usr/local/man/. debian/snort3-split/usr/share/man/
    rm -rf debian/snort3-split/usr/local/man
  fi


  # Remove empty directories left by the completed filesystem migration.
  for stage in debian/snort3-split debian/snort3-dev; do
    if test -d "$stage/usr/local"; then
      find "$stage/usr/local" -depth -type d -empty -delete
    fi
    test ! -e "$stage/usr/local"
  done
  dpkg-deb --root-owner-group -b debian/snort3-dev /tmp/snort3-dev.deb
  # Validate debug extraction independently before changing production ELF files.
  # Build-ID lookup is the standard debugger discovery mechanism.
  binary=debian/snort3-split/usr/bin/snort
  buildid=$(readelf -n "$binary" | awk "/Build ID:/ {print \$3; exit}")
  test -n "$buildid"
  case "$buildid" in *[!0-9a-f]*) exit 1;; esac
  prefix=$(printf "%s" "$buildid" | cut -c1-2)
  suffix=$(printf "%s" "$buildid" | cut -c3-)
  test -n "$suffix"
  debug="debian/snort3-dbgsym/usr/lib/debug/.build-id/$prefix/$suffix.debug"
  mkdir -p "$(dirname "$debug")" debian/snort3-dbgsym/DEBIAN
  objcopy --only-keep-debug "$binary" "$debug"
  test -s "$debug"
  test "$(readelf -n "$debug" | awk "/Build ID:/ {print \$3; exit}")" = "$buildid"
  readelf -SW "$debug" > /tmp/snort-debug-sections
  grep -Eq "[[:space:]]\\.debug_info[[:space:]]" /tmp/snort-debug-sections
  strip --strip-unneeded "$binary"
  test "$(readelf -n "$binary" | awk "/Build ID:/ {print \$3; exit}")" = "$buildid"
  readelf -SW "$binary" > /tmp/snort-runtime-sections
  if grep -Eq "[[:space:]]\\.debug_info[[:space:]]" /tmp/snort-runtime-sections; then exit 1; fi
  # Preserve detached symbols for the remaining runtime ELF payloads.
  for binary in debian/snort3-split/usr/bin/show_flows debian/snort3-split/usr/bin/snort2lua debian/snort3-split/usr/bin/u2boat debian/snort3-split/usr/bin/u2spewfoo "debian/snort3-split/usr/lib/$triplet/libml.so" "debian/snort3-split/usr/lib/$triplet/snort/daq/daq_file.so" "debian/snort3-split/usr/lib/$triplet/snort/daq/daq_hext.so"; do
    test -f "$binary"
    id=$(readelf -n "$binary" | awk "/Build ID:/ {print \$3; exit}")
    test -n "$id"
    case "$id" in *[!0-9a-f]*) exit 1;; esac
    p=$(printf "%s" "$id" | cut -c1-2)
    q=$(printf "%s" "$id" | cut -c3-)
    test -n "$q"
    detached="debian/snort3-dbgsym/usr/lib/debug/.build-id/$p/$q.debug"
    mkdir -p "$(dirname "$detached")"
    test ! -e "$detached"
    objcopy --only-keep-debug "$binary" "$detached"
    test -s "$detached"
    test "$(readelf -n "$detached" | awk "/Build ID:/ {print \$3; exit}")" = "$id"
    strip --strip-unneeded "$binary"
    test "$(readelf -n "$binary" | awk "/Build ID:/ {print \$3; exit}")" = "$id"
    readelf -SW "$binary" > /tmp/snort-runtime-sections
    if grep -Eq "[[:space:]]\\.debug_info[[:space:]]" /tmp/snort-runtime-sections; then exit 1; fi
    echo "Runtime ELF detached symbols and build ID verified: $ARCH $binary $id"
  done
  printf "%s\n" "Package: snort3-dbgsym" "Version: $VERSION" "Architecture: $ARCH" "Maintainer: Snort packaging <noreply@users.noreply.github.com>" "Section: debug" "Priority: optional" "Depends: snort3 (= $VERSION)" "Description: Snort runtime debug symbols" " Detached debugging information for the matching Snort runtime." > debian/snort3-dbgsym/DEBIAN/control
  dpkg-deb --root-owner-group -b debian/snort3-dbgsym /tmp/snort3-dbgsym.deb
  cp /tmp/snort3-dbgsym.deb /out/split-candidates/
  echo "Debug candidate build-ID and DWARF verified: $ARCH $buildid"
  rm debian/snort3-split/DEBIAN/md5sums
  (cd debian/snort3-split && find usr etc -type f -print0 | LC_ALL=C sort -z | xargs -0 md5sum > DEBIAN/md5sums)
  dpkg-deb --root-owner-group -b debian/snort3-split /tmp/snort3-split.deb
  test -d /out/split-candidates
  cp /tmp/snort3-split.deb /tmp/snort3-dev.deb /out/split-candidates/
  # Collect the native target Lintian baseline before enforcing a tag policy.
  # Tool execution failures are fatal; existing policy findings are reported
  # without treating this baseline as final Debian policy acceptance.
  apt-get install -y --no-install-recommends lintian
  lintian --version
  lintian --allow-root --fail-on none /tmp/snort3-split.deb /tmp/snort3-dev.deb /tmp/snort3-dbgsym.deb
  echo "Native Lintian baseline collected: $ARCH"
  echo "Development candidate assembly passed: $ARCH"
  echo "Debhelper package assembly passed: $ARCH"
'
# Fresh container: fetch and verify the same LibDAQ release before installing.
docker run --rm -v "$PWD/packages:/out:ro" -v "$PWD/scripts/fetch-daq.sh:/fetch-daq.sh:ro" -e DAQ="$daq" -e ARCH="$arch" -e LIBDAQ_CHECKSUM_SHA256="${LIBDAQ_CHECKSUM_SHA256:?}" "ubuntu:26.04${BASE_DIGEST:?}" sh -ec '
  test "$(dpkg --print-architecture)" = "$ARCH"
  case "$ARCH" in amd64) triplet=x86_64-linux-gnu;; arm64) triplet=aarch64-linux-gnu;; *) exit 1;; esac
  apt-get update
  apt-get install -y --no-install-recommends curl ca-certificates
  sh /fetch-daq.sh "$DAQ" "$LIBDAQ_CHECKSUM_SHA256"
  # Ubuntu minimal images exclude documentation via dpkg path-exclude.
  # Include our build provenance explicitly before strict verification.
  printf "%s\n" "path-include=/usr/share/doc/snort3/build-info.txt" > /etc/dpkg/dpkg.cfg.d/zz-snort-validation
  apt-get install -y --no-install-recommends /packages/libdaq3_*.deb /packages/libdaq3-modules_*.deb /out/snort3_*.deb
  test -s /usr/share/doc/snort3/build-info.txt
  test "$(command -v snort)" = /usr/bin/snort
  test ! -e /usr/local/bin/snort
  # Preserve diagnostic output and distinguish verification errors from mismatches.
  verification=$(dpkg -V snort3 2>&1) || { printf "%s\n" "$verification" >&2; exit 1; }
  if test -n "$verification"; then
    printf "Package verification reported:\n%s\n" "$verification" >&2
    exit 1
  fi
  snort --version
  snort --daq-dir "/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || case "$ARCH" in amd64) echo x86_64-linux-gnu;; arm64) echo aarch64-linux-gnu;; esac)/daq" --daq-list > /tmp/modules
  cat /tmp/modules
  for m in afpacket bpf dump fst nfq pcap savefile trace gwlb; do grep -E "^$m\\(" /tmp/modules; done
  ldd /usr/bin/snort > /tmp/ldd
  cat /tmp/ldd
  ! grep -q "not found" /tmp/ldd
  ! dpkg-query -W libdaq3-dev
  # Phase 3: exercise package lifecycle on the same native clean container.
  # Reinstall first to exercise maintainer scripts without changing dependencies.
  apt-get install -y --reinstall --no-install-recommends /out/snort3_*.deb
  snort --version
  # Verify every DAQ package independently, not merely one matching line.
  for pkg in libdaq3 libdaq3-modules; do
    test "$(dpkg-query -W -f="\${db:Status-Status}" "$pkg")" = installed
  done
  conf=/etc/snort/snort.lua
  test ! -e /usr/local/etc/snort/snort.lua
  snort -T --daq-dir "/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || case "$ARCH" in amd64) echo x86_64-linux-gnu;; arm64) echo aarch64-linux-gnu;; esac)/daq" -c "$conf"
  test -f "$conf"
  printf "\\n-- local administrator change\\n" >> "$conf"
  # Exercise a real dpkg version transition using an isolated older fixture.
  # The payload is identical; this tests version ordering and conffile handling,
  # not compatibility with a historical upstream Snort release.
  current=$(dpkg-query -W -f="\${Version}" snort3)
  older="0~$current"
  dpkg --compare-versions "$older" lt "$current"
  mkdir -p /tmp/snort-upgrade-fixture
  dpkg-deb -R /out/snort3_*.deb /tmp/snort-upgrade-fixture
  sed -i "s/^Version: .*/Version: $older/" /tmp/snort-upgrade-fixture/DEBIAN/control
  dpkg-deb --root-owner-group -b /tmp/snort-upgrade-fixture /tmp/snort-older.deb
  apt-get install -y --allow-downgrades --no-install-recommends /tmp/snort-older.deb
  test "$(dpkg-query -W -f="\${Version}" snort3)" = "$older"
  apt-get install -y --no-install-recommends /out/snort3_*.deb
  test "$(dpkg-query -W -f="\${Version}" snort3)" = "$current"
  grep -q "local administrator change" "$conf"
  snort --version
  echo "Native version-transition fixture passed: $ARCH"
  # Exercise preservation on reinstall before testing removal and purge.
  apt-get install -y --reinstall --no-install-recommends /out/snort3_*.deb
  grep -q "local administrator change" "$conf"
  snort --version
  apt-get remove -y snort3
  grep -q "local administrator change" "$conf"
  ! test -e /usr/bin/snort
  apt-get purge -y snort3
  ! test -e "$conf"
  if dpkg-query -W -f="\${db:Status-Status}" snort3 2>/dev/null | grep -Eq "^(installed|config-files)$"; then
    echo "Snort package was not fully purged" >&2
    exit 1
  fi
  # Verify removal did not remove separately managed DAQ runtime packages.
  for pkg in libdaq3 libdaq3-modules; do
    test "$(dpkg-query -W -f="\${db:Status-Status}" "$pkg")" = installed
  done
  apt-get install -y --no-install-recommends /out/snort3_*.deb
  snort --version
  snort --daq-dir "/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || case "$ARCH" in amd64) echo x86_64-linux-gnu;; arm64) echo aarch64-linux-gnu;; esac)/daq" --daq-list > /tmp/modules
  for m in afpacket bpf dump fst nfq pcap savefile trace gwlb; do grep -E "^$m\\(" /tmp/modules; done
  echo "Native package reinstall, remove, purge and fresh reinstall passed: $ARCH"
  apt-get install -y --reinstall --no-install-recommends /out/split-candidates/snort3-split.deb
  test ! -e /usr/lib/$triplet/pkgconfig/snort.pc
  snort --version
  apt-get install -y --no-install-recommends /out/split-candidates/snort3-dev.deb
  test -s /usr/lib/$triplet/pkgconfig/snort.pc
  test -d /usr/include/snort
  test -s "/usr/lib/$triplet/libapi_def.a"
  test -s "/usr/lib/$triplet/libml.so"
  ! test -e /usr/local/lib/libml.so
  ldd /usr/bin/snort > /tmp/split-ldd
  ! grep -q "not found" /tmp/split-ldd
  test ! -e /usr/local/include/snort/framework/module.h
  dev_version=$(dpkg-query -W -f="\${Version}" snort3-dev)
  printf "Development package version: %s; expected: %s\n" "$dev_version" "$current"
  test "$dev_version" = "$current"
  apt-get purge -y snort3-dev
  test ! -e /usr/include/snort/framework/module.h
  test ! -e /usr/lib/$triplet/pkgconfig/snort.pc
  snort --version
  # Exercise the actual production split runtime lifecycle, not only the monolith.
  snort --daq-dir "/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || case "$ARCH" in amd64) echo x86_64-linux-gnu;; arm64) echo aarch64-linux-gnu;; esac)/daq" --daq-list > /tmp/modules
  for m in afpacket bpf dump fst nfq pcap savefile trace gwlb; do grep -E "^$m\\(" /tmp/modules; done
  printf "\\n-- split runtime administrator change\\n" >> "$conf"
  apt-get remove -y snort3
  grep -q "split runtime administrator change" "$conf"
  ! test -e /usr/bin/snort
  apt-get purge -y snort3
  ! test -e "$conf"
  apt-get install -y --no-install-recommends /out/split-candidates/snort3-split.deb
  snort --version
  test ! -e /usr/lib/$triplet/pkgconfig/snort.pc
  apt-get install -y --no-install-recommends /out/split-candidates/snort3-dev.deb
  test -s /usr/lib/$triplet/pkgconfig/snort.pc
  test -d /usr/include/snort
  test ! -e /usr/local/include/snort/framework/module.h
  apt-get install -y --no-install-recommends /out/split-candidates/snort3-dbgsym.deb
  test "$(dpkg-query -W -f="\${Version}" snort3-dbgsym)" = "$current"
  dpkg -L snort3-dbgsym | grep -E "/[0-9a-f]+\\.debug$" > /tmp/snort-debug-files
  # Compare installed debug paths with the exact candidate payload.
  dpkg-deb --fsys-tarfile /out/split-candidates/snort3-dbgsym.deb |
    tar -tf - | grep -E "^\./usr/lib/debug/\.build-id/[0-9a-f]+/[0-9a-f]+\.debug$" |
    cut -c2- | LC_ALL=C sort > /tmp/snort-expected-debug-files
  test -s /tmp/snort-expected-debug-files
  LC_ALL=C sort /tmp/snort-debug-files > /tmp/snort-installed-debug-files
  cmp /tmp/snort-expected-debug-files /tmp/snort-installed-debug-files
  while IFS= read -r debug_file; do
    test -s "$debug_file"
  done < /tmp/snort-debug-files
  apt-get purge -y snort3-dbgsym
  while IFS= read -r debug_file; do
    test ! -e "$debug_file"
  done < /tmp/snort-debug-files
  snort --version
  echo "Native debug candidate install and purge passed: $ARCH"
  test -s /usr/share/snort/odp/version.conf
  test ! -e /usr/local/etc/snort/odp
  snort -T --daq-dir "/usr/lib/$triplet/daq" -c "$conf"
  echo "Native relocated OpenAppID resource and configuration validation passed: $ARCH"
  test ! -e /usr/local/lib/snort/daq
  test ! -e /usr/local/man
  snort --daq-dir "/usr/lib/$triplet/daq" --daq-dir "/usr/lib/$triplet/snort/daq" --daq-list > /tmp/all-daq-modules
  for m in afpacket bpf dump fst nfq pcap savefile trace gwlb file hext; do grep -E "^$m\\(" /tmp/all-daq-modules; done
  echo "Native relocated internal DAQ modules validated: $ARCH"
  for rel in snort/lua/snort_plugin.lua snort/network_inspectors/appid/mp_data_bus.cc; do
    test -s "/usr/include/$rel"
    test ! -e "/usr/local/include/$rel"
  done
  echo "Native extension resource relocation validated: $ARCH"
  dpkg-query -W -f="\${Conffiles}" snort3 > /tmp/snort-conffiles
  for rule in file_magic.rules sensitive_data.rules; do
    grep -F "/etc/snort/$rule " /tmp/snort-conffiles
  done
  echo "Native rule conffile registration validated: $ARCH"
  echo "Native production split clean lifecycle passed: $ARCH"
  echo "Native split candidate install and purge passed: $ARCH"
'
# Publish only the exact split candidates exercised above, not the monolith.
runtime="packages/snort3_${version}_${arch}.deb"
dev="packages/snort3-dev_${version}_${arch}.deb"
for pair in "snort3:snort3-split" "snort3-dev:snort3-dev" "snort3-dbgsym:snort3-dbgsym"; do
  name=${pair%%:*}
  candidate="packages/split-candidates/${pair#*:}.deb"
  test "$(dpkg-deb -f "$candidate" Package)" = "$name"
  test "$(dpkg-deb -f "$candidate" Version)" = "$version"
  test "$(dpkg-deb -f "$candidate" Architecture)" = "$arch"
done
test "$(dpkg-deb -f packages/split-candidates/snort3-dev.deb Depends)" = "snort3 (= $version)"
mv -f packages/split-candidates/snort3-split.deb "$runtime"
mv packages/split-candidates/snort3-dev.deb "$dev"
test "$(dpkg-deb -f packages/split-candidates/snort3-dbgsym.deb Depends)" = "snort3 (= $version)"
mv packages/split-candidates/snort3-dbgsym.deb "packages/snort3-dbgsym_${version}_${arch}.deb"
rmdir packages/split-candidates
echo "Validated split production artifacts ready: $arch"

while IFS= read -r clause; do
  if [[ $clause =~ $minimum_pattern ]]; then
    pkg=${BASH_REMATCH[1]}
    ver=${BASH_REMATCH[2]}
    if [[ ! -v minimum[$pkg] ]] || dpkg --compare-versions "$ver" gt "${minimum[$pkg]}"; then
      minimum[$pkg]=$ver
    fi
  elif [[ $clause =~ $exact_pattern ]]; then
    pkg=${BASH_REMATCH[1]}
    ver=${BASH_REMATCH[2]}
    if [[ -v exact[$pkg] ]]; then test "${exact[$pkg]}" = "$ver"; fi
    exact[$pkg]=$ver
  else
    other+=("$clause")
  fi
done < <(printf '%s\n%s\n%s\n' "$deps" "$system" "$shlibs" |
  tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | awk 'NF')
depends=$(
  {
    for pkg in "${!exact[@]}"; do
      if [[ -v minimum[$pkg] ]]; then
        dpkg --compare-versions "${exact[$pkg]}" ge "${minimum[$pkg]}" || exit 1
      fi
      printf '%s (= %s)\n' "$pkg" "${exact[$pkg]}"
    done
    for pkg in "${!minimum[@]}"; do
      if [[ ! -v exact[$pkg] ]]; then printf '%s (>= %s)\n' "$pkg" "${minimum[$pkg]}"; fi
    done
    printf '%s\n' "${other[@]}"
  } | LC_ALL=C sort -u | awk 'NF' | paste -sd, -
)
test -n "$depends"
# Acceptance checkpoint:
# CI 82 (49108323698), 29c85c81: push workflow successful.
# Replace fixed debug count with exact candidate/installed inventory comparison;
# native acceptance of this change pending.
# CI 81 (49102728940), ab977821: both native jobs failed after debug package install;
# legacy single-file assertion cannot handle eight paths. Validate every path and purge.
# CI 80 (49097201389), e538ada683164a58fbfd4a12b4e7b775a5554dd4:
# all six jobs passed; raw native logs confirm main executable stripping removed its Lintian error.
# Extend detached symbol preservation and stripping to seven remaining runtime ELF files.
# CI 79 (49091610430), 7075876bf51542a0bb00d7ce43087f380eda8acb:
# all six jobs passed; both native logs verify rule conffiles and clean lifecycle.
# Publication logs verify all six package checksums. Lintian still flags unstripped ELF.
# Strip the main executable after detached DWARF extraction; preserve its build ID.
# CI 78 (49075741219), 3dd3b50af080bbd20faf04bfa1e35c2a74b1e6eb:
# all six jobs passed; native extension relocation verified in both raw logs.
# Lintian reports residual local directories and two unregistered rule conffiles.
# Remove only empty local directories and register rule files; reject residual payload.
# CI 76 (49065680025), 3bf9ae19af117ffff3da36856911381c72536010:
# all six jobs passed; both native logs confirm internal DAQ discovery.
# Remaining local include resources and missing Debian changelogs addressed next.
# CI 71 (49033196013), c5269208bb9d0dc072ab7f9636183908ffa59478:
# native split lifecycle and all six jobs passed; Lintian header paths remain.
# Move development headers and update pkg-config includedir; validate natively.
# CI 70 (49027192562), a90da009533d2b5e09eb083d7f40f5de0b17ef89:
# all six jobs passed; both native builds and six published checksums passed.
# Remove redundant DAQ symlink from Debian payload; use canonical multiarch path.
# CI 74 (49055391550), 7b55d4a6b3112d7cbdbe8673c4ae9cc2e7c7c26c:
# all six jobs green; native split lifecycle and six published checksums passed.
# CI 75 (49060584712), c2102b45bf2d94b21f19eca6520af999cfe33e98:
# all six jobs passed; relocated OpenAppID and split lifecycle passed both arches;
# all six published package checksums verified. Lintian still reports local paths.
# Move internal DAQ modules and upstream man hierarchy; validate discovery.
# CI 73 (49050115118): both native builds failed in pkg-config sed; shell expanded $@.
# Escape the regex end anchor inside the double-quoted sed expression. Publication skipped.
# Default discovery and remaining library relocation still require validation.
# #40 / 48289748044: scheduled and manual unchanged-input skip.
# #41 / 48419372047: recovery decision fixtures; full recovery pending.
# #42 / 48438085345 / 13a75aa55094c4f1d323b57146722b69bba980c6:
# native amd64/arm64 version transition, conffiles, remove/purge/reinstall.
# Owner accepted phases 1-2 on 2026-12-10; remaining patch/cache/LibML and
# full recovery tests are nonblocking debt. Phase 3-5 gates remain.
# #43 / 48455043722 / f5a52fcb121c9c917e7c88b339d6272f6529346e:
# ABI dependency gate passed on native amd64 and arm64; publication passed.
# #45 / 48478160765 / c964ab4aeaab880c028699f638d70c96e2b335c4:
# both native builds failed: dpkg-deb rejects symlink staging root; publication skipped.
# #46 / 48485895067 / 8e793c48dff01b3505571015438fc6b62f714fff:
# real-directory assembly and native lifecycle passed on both architectures.
# #48 / 48637840816 / b89c4c3801d0f77d39a6b2024b5dc31f7c1ee04e:
# development candidate assembly passed on native amd64 and arm64.
# #49 / 48649313890 / 3b5020fcdd93862eef887251632a5d0d7871c500:
# both native builds installed split runtime and dev, then failed post-install assertion.
# Correct literal quote characters in dpkg-query format; rerun native gates.
# CI 51 (48670595611), fa081e8078544f674a7e3f9fb8005e82f8b74d01:
# native amd64/arm64 split install and purge passed; runner cleanup failed.
# CI 52 (48677101953), 3f247e46f890f8383c1dd93960c775fdf90d6a6c:
# both native split install/purge and cleanup passed; all six jobs green.
# CI 53 (48696715160), 082c20f4e7eb3c74594a000a03f4d9781f66c394:
# all six jobs passed; native split tests and published dev checksums passed.
# CI 54 (48704418240), 8ca779a9c58dfcd6618196464ce3867e5e8bafbf:
# native split lifecycle and published runtime/dev checksums passed both arches.
# CI 56 (48726884180), 03cc66e2d2fe9a759215c88d09788bcd91492aaf:
# all six jobs green; native debug install/purge passed amd64 and arm64.
# CI 57 (48734838761), 0592f91b73e5ce5882c82da2648f07ae58908d69:
# all six jobs green; native split/debug lifecycle and published debug checksums passed both arches.
# CI 58 (48761924610), 9805fae00f0a7238dd0b791da93d5f5415928262:
# all six jobs green; native Lintian baseline collected on both arches.
# CI 59 (48790239152), 1609e6e2bb8ad39c8f6a28e207b5a03adcdc8426:
# all six jobs green; native split lifecycle and release checksum logs passed both arches.
# CI 67 (49008802045), f85e9bdc0d1b34096cd3fe56e497da62334f90fb:
# both native builds and publication/promotion passed; six checksums verified.
# Owner authorized Debian filesystem migration without interim compatibility.
# CI 69 (49021127704): both native config tests failed on missing file_magic.rules
# and default DAQ discovery. Move companion rules and use verified DAQ directory.
# CI 68 (49017145991), 973701f4cf69308979a7c44212287a28eedfaaff:
# native executable relocation, lifecycle, six checksums and promotion passed.
# Next bounded migration: Lua configuration and explicit configuration test.
# CI 72 (49044640449), 2433b5a34f8a26bca7ae5891cb645ae52a287449:
# native header migration and split lifecycle passed both arches; six checksums verified.
# Strict Lintian and final compliant-package upgrade tests remain open.
cat > "$root/DEBIAN/control" <<EOF
Package: snort3
Version: $version
Architecture: $arch
Maintainer: datmanslo <47718948+datmanslo@users.noreply.github.com>
Section: net
Priority: optional
Depends: $depends
Description: Snort 3 network intrusion detection and prevention system
 Built and tested natively for Ubuntu 26.04.
EOF
printf 'activate-noawait ldconfig\n' > "$root/DEBIAN/triggers"
chmod 755 "$root/usr/bin/appid_detector_builder.sh"
mkdir -p "$root/usr/share/doc/snort3"
printf 'repository_commit=%s\nsnort_ref=%s\nlibdaq_release=%s\nlibml_commit=%s\narchitecture=%s\ndistro=ubuntu-26.04\nworkflow_run=%s\n' "$GITHUB_SHA" "$snort" "$daq" "$ml" "$arch" "$GITHUB_RUN_ID" > "$root/usr/share/doc/snort3/build-info.txt"
cp "$root/usr/share/doc/snort3/build-info.txt" "packages/build-info-$arch.txt"
# Preserve administrator-edited Lua configuration across upgrades and removal.
# Exclude generated version/build metadata and OpenAppID data.
find "$root/etc/snort" -maxdepth 1 -type f \( -name '*.lua' -o -name '*.rules' \) -printf '/etc/snort/%f\n' | LC_ALL=C sort > "$root/DEBIAN/conffiles"
test -s "$root/DEBIAN/conffiles"
# Use debhelper for payload checksums and final package assembly. Run on
# the native Ubuntu target, not the older GitHub runner distribution.
docker run --rm --entrypoint sh \
  -v "$root:/stage" -v "$PWD/packages:/out" \
  -e VERSION="$version" -e ARCH="$arch" snort-validation:local -ec '
  apt-get update
  apt-get install -y --no-install-recommends debhelper binutils
  mkdir -p /tmp/snort-debhelper/debian
  cd /tmp/snort-debhelper
  printf "%s\n" "Source: snort3" "Section: net" "Priority: optional" "Maintainer: Snort packaging <noreply@users.noreply.github.com>" "Build-Depends: debhelper-compat (= 13)" "" "Package: snort3" "Architecture: any" "Description: Snort runtime" > debian/control
  printf "snort3 (%s) unstable; urgency=medium\n\n  * Native build.\n\n -- Snort packaging <noreply@users.noreply.github.com>  Thu, 01 Jan 1970 00:00:00 +0000\n" "$VERSION" > debian/changelog
  # dpkg-deb rejects a symlink as the treewalk root. Preserve payload symlinks
  # and modes while staging into a real package directory.
  mkdir debian/snort3
  cp -a /stage/. debian/snort3/
  test ! -L debian/snort3
  # Record candidate development and debug payload paths for package splitting.
  find debian/snort3/usr/local -type f \
    \( -name "*.a" -o -name "*.h" -o -name "*.hpp" -o -name "*.pc" -o -name "*.debug" -o -name "*.cmake" \) -print | LC_ALL=C sort
  dh_md5sums -psnort3
  test -s debian/snort3/DEBIAN/md5sums
  (cd debian/snort3 && md5sum --quiet -c DEBIAN/md5sums)
  dh_builddeb -psnort3 --destdir=/out -- --root-owner-group
  test -s "/out/snort3_${VERSION}_${ARCH}.deb"
  # Build a non-published development candidate first; keep the production
  # runtime payload intact until the split and release gates are integrated.
  mkdir -p debian/snort3-dev/DEBIAN
  find debian/snort3/usr/local -type f \
    \( -name "*.a" -o -name "*.h" -o -name "*.hpp" -o -name "*.pc" -o -name "*.cmake" \) -print |
  while IFS= read -r file; do
    rel=${file#debian/snort3/}
    mkdir -p "debian/snort3-dev/$(dirname "$rel")"
    cp -a "$file" "debian/snort3-dev/$rel"
  done
  test -s debian/snort3-dev/usr/local/lib/pkgconfig/snort.pc
  printf "%s\n" "Package: snort3-dev" "Version: $VERSION" "Architecture: $ARCH" "Maintainer: Snort packaging <noreply@users.noreply.github.com>" "Section: libdevel" "Priority: optional" "Depends: snort3 (= $VERSION)" "Description: Snort development files" " Headers, static libraries and build metadata for Snort extensions." > debian/snort3-dev/DEBIAN/control
  dpkg-deb --root-owner-group -b debian/snort3-dev /tmp/snort3-dev.deb
  test "$(dpkg-deb -f /tmp/snort3-dev.deb Depends)" = "snort3 (= $VERSION)"
  dpkg-deb -c /tmp/snort3-dev.deb
  # Exercise the split in a disposable staging tree; production remains intact.
  cp -a debian/snort3 debian/snort3-split
  find debian/snort3-dev/usr/local -type f -print |
  while IFS= read -r file; do
    rel=${file#debian/snort3-dev/}
    cmp "$file" "debian/snort3-split/$rel"
    rm "debian/snort3-split/$rel"
    test ! -e "debian/snort3-split/$rel"
  done
  # Move development headers only after removing their original runtime copies.
  # Keep runtime Lua resources and library metadata unchanged in this step.
  mkdir -p debian/snort3-dev/usr/include
  cp -a debian/snort3-dev/usr/local/include/. debian/snort3-dev/usr/include/
  rm -rf debian/snort3-dev/usr/local/include
  test -d debian/snort3-dev/usr/include/snort
  find debian/snort3-dev/usr/local/lib/pkgconfig -name "*.pc" -type f -exec sed -i -e "s@^includedir=.*@includedir=/usr/include@" -e "s@/usr/local/include@/usr/include@g" {} +
  # Move development archives and pkg-config metadata after payload separation.
  triplet=$(dpkg-architecture -qDEB_HOST_MULTIARCH)
  devlib="debian/snort3-dev/usr/lib/$triplet"
  mkdir -p "$devlib"
  mv debian/snort3-dev/usr/local/lib/*.a "$devlib/"
  mv debian/snort3-dev/usr/local/lib/pkgconfig "$devlib/"
  find "$devlib/pkgconfig" -name "*.pc" -type f -exec sed -i -e "s@^prefix=/usr/local\$@prefix=/usr@" -e "s@^libdir=.*@libdir=/usr/lib/$triplet@" -e "s@/usr/local/lib@/usr/lib/$triplet@g" {} +
  test -s "$devlib/pkgconfig/snort.pc"
  test -s "$devlib/libapi_def.a"
  # Runtime LibML must follow its development metadata.
  mkdir -p "debian/snort3-split/usr/lib/$triplet"
  mv debian/snort3-split/usr/local/lib/libml.so "debian/snort3-split/usr/lib/$triplet/"
  # Move immutable OpenAppID resources out of the local administrator hierarchy.
  mkdir -p debian/snort3-split/usr/share/snort
  mv debian/snort3-split/usr/local/etc/snort/odp debian/snort3-split/usr/share/snort/
  test -s debian/snort3-split/usr/share/snort/odp/version.conf
  find debian/snort3-split/etc/snort -type f -name "*.lua" -exec sed -i "s@/usr/local/etc/snort/odp@/usr/share/snort/odp@g" {} +
  # Keep generated build metadata with the package documentation.
  mv debian/snort3-split/usr/local/etc/snort/version.txt debian/snort3-split/usr/share/doc/snort3/
  mv debian/snort3-split/usr/local/etc/snort/libdaq-build-info.txt debian/snort3-split/usr/share/doc/snort3/
  rmdir debian/snort3-split/usr/local/etc/snort debian/snort3-split/usr/local/etc
  # Move internal DAQ plugins without changing ownership of external LibDAQ modules.
  mkdir -p "debian/snort3-split/usr/lib/$triplet/snort"
  mv debian/snort3-split/usr/local/lib/snort/daq "debian/snort3-split/usr/lib/$triplet/snort/"
  test -s "debian/snort3-split/usr/lib/$triplet/snort/daq/daq_file.so"
  test -s "debian/snort3-split/usr/lib/$triplet/snort/daq/daq_hext.so"
  # Preserve remaining upstream extension sources at standard include paths.
  for rel in snort/lua/snort_plugin.lua snort/network_inspectors/appid/mp_data_bus.cc; do
    src="debian/snort3-split/usr/local/include/$rel"
    dst="debian/snort3-split/usr/include/$rel"
    test -f "$src"
    mkdir -p "$(dirname "$dst")"
    test ! -e "$dst"
    mv "$src" "$dst"
  done
  # Install Debian changelog for each binary package.
  for pkg in snort3 snort3-dev snort3-dbgsym; do
    stage="debian/$pkg"
    if test "$pkg" = snort3; then stage=debian/snort3-split; fi
    mkdir -p "$stage/usr/share/doc/$pkg"
    gzip -n -9 -c debian/changelog > "$stage/usr/share/doc/$pkg/changelog.Debian.gz"
  done
  # Preserve any upstream manual pages in the standard hierarchy.
  if test -d debian/snort3-split/usr/local/man; then
    mkdir -p debian/snort3-split/usr/share/man
    cp -a debian/snort3-split/usr/local/man/. debian/snort3-split/usr/share/man/
    rm -rf debian/snort3-split/usr/local/man
  fi


  # Remove empty directories left by the completed filesystem migration.
  for stage in debian/snort3-split debian/snort3-dev; do
    if test -d "$stage/usr/local"; then
      find "$stage/usr/local" -depth -type d -empty -delete
    fi
    test ! -e "$stage/usr/local"
  done
  dpkg-deb --root-owner-group -b debian/snort3-dev /tmp/snort3-dev.deb
  # Validate debug extraction independently before changing production ELF files.
  # Build-ID lookup is the standard debugger discovery mechanism.
  binary=debian/snort3-split/usr/bin/snort
  buildid=$(readelf -n "$binary" | awk "/Build ID:/ {print \$3; exit}")
  test -n "$buildid"
  case "$buildid" in *[!0-9a-f]*) exit 1;; esac
  prefix=$(printf "%s" "$buildid" | cut -c1-2)
  suffix=$(printf "%s" "$buildid" | cut -c3-)
  test -n "$suffix"
  debug="debian/snort3-dbgsym/usr/lib/debug/.build-id/$prefix/$suffix.debug"
  mkdir -p "$(dirname "$debug")" debian/snort3-dbgsym/DEBIAN
  objcopy --only-keep-debug "$binary" "$debug"
  test -s "$debug"
  test "$(readelf -n "$debug" | awk "/Build ID:/ {print \$3; exit}")" = "$buildid"
  readelf -SW "$debug" > /tmp/snort-debug-sections
  grep -Eq "[[:space:]]\\.debug_info[[:space:]]" /tmp/snort-debug-sections
  strip --strip-unneeded "$binary"
  test "$(readelf -n "$binary" | awk "/Build ID:/ {print \$3; exit}")" = "$buildid"
  readelf -SW "$binary" > /tmp/snort-runtime-sections
  if grep -Eq "[[:space:]]\\.debug_info[[:space:]]" /tmp/snort-runtime-sections; then exit 1; fi
  # Preserve detached symbols for the remaining runtime ELF payloads.
  for binary in debian/snort3-split/usr/bin/show_flows debian/snort3-split/usr/bin/snort2lua debian/snort3-split/usr/bin/u2boat debian/snort3-split/usr/bin/u2spewfoo "debian/snort3-split/usr/lib/$triplet/libml.so" "debian/snort3-split/usr/lib/$triplet/snort/daq/daq_file.so" "debian/snort3-split/usr/lib/$triplet/snort/daq/daq_hext.so"; do
    test -f "$binary"
    id=$(readelf -n "$binary" | awk "/Build ID:/ {print \$3; exit}")
    test -n "$id"
    case "$id" in *[!0-9a-f]*) exit 1;; esac
    p=$(printf "%s" "$id" | cut -c1-2)
    q=$(printf "%s" "$id" | cut -c3-)
    test -n "$q"
    detached="debian/snort3-dbgsym/usr/lib/debug/.build-id/$p/$q.debug"
    mkdir -p "$(dirname "$detached")"
    test ! -e "$detached"
    objcopy --only-keep-debug "$binary" "$detached"
    test -s "$detached"
    test "$(readelf -n "$detached" | awk "/Build ID:/ {print \$3; exit}")" = "$id"
    strip --strip-unneeded "$binary"
    test "$(readelf -n "$binary" | awk "/Build ID:/ {print \$3; exit}")" = "$id"
    readelf -SW "$binary" > /tmp/snort-runtime-sections
    if grep -Eq "[[:space:]]\\.debug_info[[:space:]]" /tmp/snort-runtime-sections; then exit 1; fi
    echo "Runtime ELF detached symbols and build ID verified: $ARCH $binary $id"
  done
  printf "%s\n" "Package: snort3-dbgsym" "Version: $VERSION" "Architecture: $ARCH" "Maintainer: Snort packaging <noreply@users.noreply.github.com>" "Section: debug" "Priority: optional" "Depends: snort3 (= $VERSION)" "Description: Snort runtime debug symbols" " Detached debugging information for the matching Snort runtime." > debian/snort3-dbgsym/DEBIAN/control
  dpkg-deb --root-owner-group -b debian/snort3-dbgsym /tmp/snort3-dbgsym.deb
  cp /tmp/snort3-dbgsym.deb /out/split-candidates/
  echo "Debug candidate build-ID and DWARF verified: $ARCH $buildid"
  rm debian/snort3-split/DEBIAN/md5sums
  (cd debian/snort3-split && find usr etc -type f -print0 | LC_ALL=C sort -z | xargs -0 md5sum > DEBIAN/md5sums)
  dpkg-deb --root-owner-group -b debian/snort3-split /tmp/snort3-split.deb
  test -d /out/split-candidates
  cp /tmp/snort3-split.deb /tmp/snort3-dev.deb /out/split-candidates/
  # Collect the native target Lintian baseline before enforcing a tag policy.
  # Tool execution failures are fatal; existing policy findings are reported
  # without treating this baseline as final Debian policy acceptance.
  apt-get install -y --no-install-recommends lintian
  lintian --version
  lintian --allow-root --fail-on none /tmp/snort3-split.deb /tmp/snort3-dev.deb /tmp/snort3-dbgsym.deb
  echo "Native Lintian baseline collected: $ARCH"
  echo "Development candidate assembly passed: $ARCH"
  echo "Debhelper package assembly passed: $ARCH"
'
# Fresh container: fetch and verify the same LibDAQ release before installing.
docker run --rm -v "$PWD/packages:/out:ro" -v "$PWD/scripts/fetch-daq.sh:/fetch-daq.sh:ro" -e DAQ="$daq" -e ARCH="$arch" -e LIBDAQ_CHECKSUM_SHA256="${LIBDAQ_CHECKSUM_SHA256:?}" "ubuntu:26.04${BASE_DIGEST:?}" sh -ec '
  test "$(dpkg --print-architecture)" = "$ARCH"
  case "$ARCH" in amd64) triplet=x86_64-linux-gnu;; arm64) triplet=aarch64-linux-gnu;; *) exit 1;; esac
  apt-get update
  apt-get install -y --no-install-recommends curl ca-certificates
  sh /fetch-daq.sh "$DAQ" "$LIBDAQ_CHECKSUM_SHA256"
  # Ubuntu minimal images exclude documentation via dpkg path-exclude.
  # Include our build provenance explicitly before strict verification.
  printf "%s\n" "path-include=/usr/share/doc/snort3/build-info.txt" > /etc/dpkg/dpkg.cfg.d/zz-snort-validation
  apt-get install -y --no-install-recommends /packages/libdaq3_*.deb /packages/libdaq3-modules_*.deb /out/snort3_*.deb
  test -s /usr/share/doc/snort3/build-info.txt
  test "$(command -v snort)" = /usr/bin/snort
  test ! -e /usr/local/bin/snort
  # Preserve diagnostic output and distinguish verification errors from mismatches.
  verification=$(dpkg -V snort3 2>&1) || { printf "%s\n" "$verification" >&2; exit 1; }
  if test -n "$verification"; then
    printf "Package verification reported:\n%s\n" "$verification" >&2
    exit 1
  fi
  snort --version
  snort --daq-dir "/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || case "$ARCH" in amd64) echo x86_64-linux-gnu;; arm64) echo aarch64-linux-gnu;; esac)/daq" --daq-list > /tmp/modules
  cat /tmp/modules
  for m in afpacket bpf dump fst nfq pcap savefile trace gwlb; do grep -E "^$m\\(" /tmp/modules; done
  ldd /usr/bin/snort > /tmp/ldd
  cat /tmp/ldd
  ! grep -q "not found" /tmp/ldd
  ! dpkg-query -W libdaq3-dev
  # Phase 3: exercise package lifecycle on the same native clean container.
  # Reinstall first to exercise maintainer scripts without changing dependencies.
  apt-get install -y --reinstall --no-install-recommends /out/snort3_*.deb
  snort --version
  # Verify every DAQ package independently, not merely one matching line.
  for pkg in libdaq3 libdaq3-modules; do
    test "$(dpkg-query -W -f="\${db:Status-Status}" "$pkg")" = installed
  done
  conf=/etc/snort/snort.lua
  test ! -e /usr/local/etc/snort/snort.lua
  snort -T --daq-dir "/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || case "$ARCH" in amd64) echo x86_64-linux-gnu;; arm64) echo aarch64-linux-gnu;; esac)/daq" -c "$conf"
  test -f "$conf"
  printf "\\n-- local administrator change\\n" >> "$conf"
  # Exercise a real dpkg version transition using an isolated older fixture.
  # The payload is identical; this tests version ordering and conffile handling,
  # not compatibility with a historical upstream Snort release.
  current=$(dpkg-query -W -f="\${Version}" snort3)
  older="0~$current"
  dpkg --compare-versions "$older" lt "$current"
  mkdir -p /tmp/snort-upgrade-fixture
  dpkg-deb -R /out/snort3_*.deb /tmp/snort-upgrade-fixture
  sed -i "s/^Version: .*/Version: $older/" /tmp/snort-upgrade-fixture/DEBIAN/control
  dpkg-deb --root-owner-group -b /tmp/snort-upgrade-fixture /tmp/snort-older.deb
  apt-get install -y --allow-downgrades --no-install-recommends /tmp/snort-older.deb
  test "$(dpkg-query -W -f="\${Version}" snort3)" = "$older"
  apt-get install -y --no-install-recommends /out/snort3_*.deb
  test "$(dpkg-query -W -f="\${Version}" snort3)" = "$current"
  grep -q "local administrator change" "$conf"
  snort --version
  echo "Native version-transition fixture passed: $ARCH"
  # Exercise preservation on reinstall before testing removal and purge.
  apt-get install -y --reinstall --no-install-recommends /out/snort3_*.deb
  grep -q "local administrator change" "$conf"
  snort --version
  apt-get remove -y snort3
  grep -q "local administrator change" "$conf"
  ! test -e /usr/bin/snort
  apt-get purge -y snort3
  ! test -e "$conf"
  if dpkg-query -W -f="\${db:Status-Status}" snort3 2>/dev/null | grep -Eq "^(installed|config-files)$"; then
    echo "Snort package was not fully purged" >&2
    exit 1
  fi
  # Verify removal did not remove separately managed DAQ runtime packages.
  for pkg in libdaq3 libdaq3-modules; do
    test "$(dpkg-query -W -f="\${db:Status-Status}" "$pkg")" = installed
  done
  apt-get install -y --no-install-recommends /out/snort3_*.deb
  snort --version
  snort --daq-dir "/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || case "$ARCH" in amd64) echo x86_64-linux-gnu;; arm64) echo aarch64-linux-gnu;; esac)/daq" --daq-list > /tmp/modules
  for m in afpacket bpf dump fst nfq pcap savefile trace gwlb; do grep -E "^$m\\(" /tmp/modules; done
  echo "Native package reinstall, remove, purge and fresh reinstall passed: $ARCH"
  apt-get install -y --reinstall --no-install-recommends /out/split-candidates/snort3-split.deb
  test ! -e /usr/lib/$triplet/pkgconfig/snort.pc
  snort --version
  apt-get install -y --no-install-recommends /out/split-candidates/snort3-dev.deb
  test -s /usr/lib/$triplet/pkgconfig/snort.pc
  test -d /usr/include/snort
  test -s "/usr/lib/$triplet/libapi_def.a"
  test -s "/usr/lib/$triplet/libml.so"
  ! test -e /usr/local/lib/libml.so
  ldd /usr/bin/snort > /tmp/split-ldd
  ! grep -q "not found" /tmp/split-ldd
  test ! -e /usr/local/include/snort/framework/module.h
  dev_version=$(dpkg-query -W -f="\${Version}" snort3-dev)
  printf "Development package version: %s; expected: %s\n" "$dev_version" "$current"
  test "$dev_version" = "$current"
  apt-get purge -y snort3-dev
  test ! -e /usr/include/snort/framework/module.h
  test ! -e /usr/lib/$triplet/pkgconfig/snort.pc
  snort --version
  # Exercise the actual production split runtime lifecycle, not only the monolith.
  snort --daq-dir "/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || case "$ARCH" in amd64) echo x86_64-linux-gnu;; arm64) echo aarch64-linux-gnu;; esac)/daq" --daq-list > /tmp/modules
  for m in afpacket bpf dump fst nfq pcap savefile trace gwlb; do grep -E "^$m\\(" /tmp/modules; done
  printf "\\n-- split runtime administrator change\\n" >> "$conf"
  apt-get remove -y snort3
  grep -q "split runtime administrator change" "$conf"
  ! test -e /usr/bin/snort
  apt-get purge -y snort3
  ! test -e "$conf"
  apt-get install -y --no-install-recommends /out/split-candidates/snort3-split.deb
  snort --version
  test ! -e /usr/lib/$triplet/pkgconfig/snort.pc
  apt-get install -y --no-install-recommends /out/split-candidates/snort3-dev.deb
  test -s /usr/lib/$triplet/pkgconfig/snort.pc
  test -d /usr/include/snort
  test ! -e /usr/local/include/snort/framework/module.h
  apt-get install -y --no-install-recommends /out/split-candidates/snort3-dbgsym.deb
  test "$(dpkg-query -W -f="\${Version}" snort3-dbgsym)" = "$current"
  dpkg -L snort3-dbgsym | grep -E "/[0-9a-f]+\\.debug$" > /tmp/snort-debug-files
  # Compare installed debug paths with the exact candidate payload.
  dpkg-deb --fsys-tarfile /out/split-candidates/snort3-dbgsym.deb |
    tar -tf - | grep -E "^\./usr/lib/debug/\.build-id/[0-9a-f]+/[0-9a-f]+\.debug$" |
    cut -c2- | LC_ALL=C sort > /tmp/snort-expected-debug-files
  test -s /tmp/snort-expected-debug-files
  LC_ALL=C sort /tmp/snort-debug-files > /tmp/snort-installed-debug-files
  cmp /tmp/snort-expected-debug-files /tmp/snort-installed-debug-files
  while IFS= read -r debug_file; do
    test -s "$debug_file"
  done < /tmp/snort-debug-files
  apt-get purge -y snort3-dbgsym
  while IFS= read -r debug_file; do
    test ! -e "$debug_file"
  done < /tmp/snort-debug-files
  snort --version
  echo "Native debug candidate install and purge passed: $ARCH"
  test -s /usr/share/snort/odp/version.conf
  test ! -e /usr/local/etc/snort/odp
  snort -T --daq-dir "/usr/lib/$triplet/daq" -c "$conf"
  echo "Native relocated OpenAppID resource and configuration validation passed: $ARCH"
  test ! -e /usr/local/lib/snort/daq
  test ! -e /usr/local/man
  snort --daq-dir "/usr/lib/$triplet/daq" --daq-dir "/usr/lib/$triplet/snort/daq" --daq-list > /tmp/all-daq-modules
  for m in afpacket bpf dump fst nfq pcap savefile trace gwlb file hext; do grep -E "^$m\\(" /tmp/all-daq-modules; done
  echo "Native relocated internal DAQ modules validated: $ARCH"
  for rel in snort/lua/snort_plugin.lua snort/network_inspectors/appid/mp_data_bus.cc; do
    test -s "/usr/include/$rel"
    test ! -e "/usr/local/include/$rel"
  done
  echo "Native extension resource relocation validated: $ARCH"
  dpkg-query -W -f="\${Conffiles}" snort3 > /tmp/snort-conffiles
  for rule in file_magic.rules sensitive_data.rules; do
    grep -F "/etc/snort/$rule " /tmp/snort-conffiles
  done
  echo "Native rule conffile registration validated: $ARCH"
  echo "Native production split clean lifecycle passed: $ARCH"
  echo "Native split candidate install and purge passed: $ARCH"
'
# Publish only the exact split candidates exercised above, not the monolith.
runtime="packages/snort3_${version}_${arch}.deb"
dev="packages/snort3-dev_${version}_${arch}.deb"
for pair in "snort3:snort3-split" "snort3-dev:snort3-dev" "snort3-dbgsym:snort3-dbgsym"; do
  name=${pair%%:*}
  candidate="packages/split-candidates/${pair#*:}.deb"
  test "$(dpkg-deb -f "$candidate" Package)" = "$name"
  test "$(dpkg-deb -f "$candidate" Version)" = "$version"
  test "$(dpkg-deb -f "$candidate" Architecture)" = "$arch"
done
test "$(dpkg-deb -f packages/split-candidates/snort3-dev.deb Depends)" = "snort3 (= $version)"
mv -f packages/split-candidates/snort3-split.deb "$runtime"
mv packages/split-candidates/snort3-dev.deb "$dev"
test "$(dpkg-deb -f packages/split-candidates/snort3-dbgsym.deb Depends)" = "snort3 (= $version)"
mv packages/split-candidates/snort3-dbgsym.deb "packages/snort3-dbgsym_${version}_${arch}.deb"
rmdir packages/split-candidates
echo "Validated split production artifacts ready: $arch"
