# ubuntu-snort3
Docker-based build of Snort 3 from [source](https://github.com/snort3)

Modern, self-contained Dockerfile using multi-stage build to create:
- Intermediate builder stage with compilation tools and dependencies
- Minimal runtime image with only Snort 3 and necessary runtime libraries

## Usage

### Build

**Requirements:** Docker with BuildKit support (Docker 18.09+)

**Basic build (latest versions):**
```bash
docker build -t ubuntu-snort3:latest .
```

**Build with specific versions:**
```bash
docker build \
  --build-arg SNORT_VERSION=3.1.75.0 \
  --build-arg ODP_VERSION=33380 \
  -t ubuntu-snort3:3.1.75.0 .
```

**Build arguments:**
- `SNORT_VERSION` - Snort3 version/tag (default: `latest`)
  - When set to `latest`, the build automatically resolves to the most recent release tag
  - The actual version is stored in `/usr/local/etc/snort/version.txt`
- `LIBDAQ_RELEASE` - versioned libdaq-builder release (default: `v3.0.29.0-10`)
- `LIBML_VERSION` - libml version/tag (default: `main`)
- `ODP_VERSION` - OpenAppID version number (default: `33380`)
- `BUILDER_BASE` / `BUILDER_TAG` - Builder base image (default: `ubuntu:26.04`)
- `RUNTIME_BASE` / `RUNTIME_TAG` - Runtime base image (default: `ubuntu:26.04`)

**Access the builder stage (for debugging):**
```bash
docker build --target builder -t ubuntu-snort3-build:latest .
```

### Run Snort

**Check version:**
```bash
docker run --rm ubuntu-snort3:latest --version
```

**Check build version (when using SNORT_VERSION=latest):**
```bash
docker run --rm --entrypoint cat ubuntu-snort3:latest /usr/local/etc/snort/version.txt
```

**Example output:**

```bash
   ,,_     -*> Snort++ <*-
  o"  )~   Version 3.1.39.0
   ''''    By Martin Roesch & The Snort Team
           http://snort.org/contact#team
           Copyright (C) 2014-2022 Cisco and/or its affiliates. All rights reserved.
           Copyright (C) 1998-2013 Sourcefire, Inc., et al.
           Using DAQ version 3.0.9
           Using LuaJIT version 2.1.0-beta3
           Using OpenSSL 3.0.2 15 Mar 2022
           Using libpcap version 1.10.1 (with TPACKET_V3)
           Using PCRE version 8.39 2016-06-14
           Using ZLIB version 1.2.11
           Using Hyperscan version 5.4.0 2021-01-26
           Using LZMA version 5.2.5
```

**Check available DAQ modules:**
```bash
docker run --rm ubuntu-snort3:latest --daq-dir /usr/local/lib/daq --daq-list
```

**Example output:**

```bash
Available DAQ modules:
afpacket(v7): live inline multi unpriv
 Variables:
  buffer_size_mb <arg> - Packet buffer space to allocate in megabytes
  debug - Enable debugging output to stdout
  fanout_type <arg> - Fanout loadbalancing method
  fanout_flag <arg> - Fanout loadbalancing option
  use_tx_ring - Use memory-mapped TX ring
bpf(v1): inline unpriv wrapper
dump(v5): inline unpriv wrapper
 Variables:
  file <arg> - PCAP filename to output transmitted packets to (default: inline-out.pcap)
  output <arg> - Set to none to prevent output from being written to file (deprecated)
  dump-rx [arg] - Also dump received packets to their own PCAP file (default: inline-in.pcap)
fst(v1): unpriv wrapper
 Variables:
  no_binding_verdicts - Disables enforcement of binding verdicts
  enable_meta_ack - Enables support for filtering bare TCP acks
  ignore_checksums - Ignore bad checksums while decoding
gwlb(v1): inline unpriv wrapper
nfq(v8): live inline multi
 Variables:
  debug - Enable debugging output to stdout
  fail_open - Allow the kernel to bypass the netfilter queue when it is full
  queue_maxlen <arg> - Maximum queue length (default: 1024)
pcap(v4): readback live multi unpriv
 Variables:
  buffer_size <arg> - Packet buffer space to allocate in bytes
  no_promiscuous - Disables opening the interface in promiscuous mode
  no_immediate - Disables immediate mode for traffic capture (may cause unbounded blocking)
  readback_timeout - Return timeout receive status in file readback mode
savefile(v1): readback multi unpriv
trace(v1): inline unpriv wrapper
 Variables:
  file <arg> - Filename to write text traces to (default: inline-out.txt)
```

## CI/CD

This repository includes a GitHub Actions workflow that automatically builds and publishes Docker images to Docker Hub.

### Automatic Builds

The workflow triggers on:
- **Push to `main` branch** - Automatically builds and publishes when Dockerfile changes
- **Manual dispatch** - Allows building specific versions on-demand

### Published Images

Images are published to: **`datmanslo/ubuntu-snort3`**

Tags:
- `datmanslo/ubuntu-snort3:latest` - Latest Snort3 release
- `datmanslo/ubuntu-snort3:<version>` - Specific Snort version (e.g., `3.9.6.0`)

### Setup Requirements

To enable automated publishing, configure these GitHub repository secrets:
- `DOCKERHUB_USERNAME` - Your Docker Hub username
- `DOCKERHUB_TOKEN` - Docker Hub access token ([create one here](https://hub.docker.com/settings/security))

### Manual Workflow Dispatch

You can manually trigger a build with custom parameters:

1. Go to **Actions** tab in GitHub
2. Select **Build and Publish Docker Image** workflow
3. Click **Run workflow**
4. Optionally specify:
   - `snort_version` - Snort version to build (default: `latest`)
   - `odp_version` - OpenAppID version (default: `33380`)

## Snort3 Usage and Documentation

For information/documentation regarding Snort3 see the [official Snort Website](https://snort.org/snort3)

## LibDAQ integration

CI resolves a regular LibDAQ release once and installs verified architecture-specific Debian packages. Local builds default to a pinned release. Runtime contains only the DAQ runtime and modules, with a compatibility symlink for /usr/local/lib/daq. CI runs native amd64 and arm64 builds and unit tests, then publishes the exact validated images as a combined manifest. Scheduled builds check for updated dependencies. Roll back by selecting a previous LIBDAQ_RELEASE or pulling an earlier combined image tag. Live inline testing remains follow-up work.

## Upstream tracking

CI checks every six hours and skips scheduled builds when the resolved version manifest matches the latest release. The manifest records Snort tag and commit, LibDAQ release, LibML commit, Ubuntu manifest digest, repository commit and OpenAppID version. It is published with the Debian assets and covered by SHA256SUMS. Compatibility transformations are scoped to Snort 3.13.2.0; newer releases must pass the same mandatory tests without them. LibML HEAD remains the tracking policy pending selection of a stable release policy.

## Release verification

[Run 106](https://github.com/datmanslo/ubuntu-snort3/actions/runs/50199719013) passed both native split package lifecycles including coordinated synthetic upgrades, ELF and Trivy checks, signed manifest and provenance verification, and Docker promotion. The first [APT run](https://github.com/datmanslo/ubuntu-snort3/actions/runs/50201349876) signed the testing index. Native validation needs the hexadecimal portion of the lock file's SHA-256 digest.

Trivy scans each tested runtime image and produces a CycloneDX inventory. Fixable HIGH and CRITICAL findings or scanner failures block publication. Review remaining findings when updating the base image. The six-hour resolver detects changes to the Ubuntu digest and upstream releases. The SBOM describes the runtime image and may omit source-built components.

Download all assets for a signed release into an empty directory. Verify the manifest before installing any packages.

```sh
set -e
repo=datmanslo/ubuntu-snort3
workflow="$repo/.github/workflows/build-and-publish.yml"
cosign verify-blob --bundle SHA256SUMS.sigstore.json --certificate-identity "https://github.com/$workflow@refs/heads/main" --certificate-oidc-issuer https://token.actions.githubusercontent.com SHA256SUMS
gh attestation verify SHA256SUMS --repo "$repo" --bundle provenance.jsonl --signer-workflow "$workflow"
sha256sum --strict -c SHA256SUMS
```

## Signed APT channels for Ubuntu 26.04

The Signed APT channels workflow publishes a flat index containing amd64 and arm64 packages. Each Filename points directly to a versioned release. Testing advances first. Both native runners must install that version from testing and validate Snort before stable receives identical signed metadata. The first publication requires a dedicated ASCII-armored OpenPGP signing key in the Actions secret APT_SIGNING_KEY, its optional APT_SIGNING_PASSPHRASE and the uppercase full primary fingerprint in the variable APT_SIGNING_FINGERPRINT. Distribute the fingerprint independently.

After a successful stable publication, set EXPECTED_FINGERPRINT to that trusted value. Use apt-testing in place of apt-stable to opt in to testing. Install the matching libdaq3 and libdaq3-modules from [LibDAQ releases](https://github.com/datmanslo/libdaq-builder/releases) first. Use the tag and checksum manifest digest in the verified versions.lock.json. Verify the digest of the LibDAQ SHA256SUMS before checking the two native packages against it.

```bash
set -euo pipefail
base=https://github.com/datmanslo/ubuntu-snort3/releases/download
channel=apt-stable
curl -fsSL "$base/$channel/snort3.gpg" -o snort3.gpg
test "$(gpg --show-keys --with-colons snort3.gpg | awk -F: '$1=="fpr" {print $10; exit}')" = "${EXPECTED_FINGERPRINT:?}"
sudo install -Dm644 snort3.gpg /etc/apt/keyrings/snort3.gpg
echo "deb [signed-by=/etc/apt/keyrings/snort3.gpg,$EXPECTED_FINGERPRINT] $base/ $channel/" | sudo tee /etc/apt/sources.list.d/snort3.list
sudo apt-get update --error-on=any
sudo apt-get install snort3
snort --version
```

Install snort3-dev or snort3-dbgsym alongside the same runtime version if needed. For upgrades, check the matching DAQ revision first and upgrade all installed Snort packages together. Back up /etc/snort and validate the configuration before restarting capture. For rollback, dispatch Signed APT channels with the retained signed release tag. The same native gates run again. Restore that release's DAQ and request its explicit package versions with apt-get install --allow-downgrades. Keep both channel targets and the latest verified build per upstream version. Only signed releases qualify for APT rollback. Cleanup leaves Git tags intact.
