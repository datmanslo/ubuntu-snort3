# Snort 3 for Ubuntu

Run [Snort 3](https://www.snort.org/snort3) in Docker or install it on Ubuntu 26.04. This repository builds the intrusion detection engine from [upstream source](https://github.com/snort3/snort3) for **amd64** and **arm64**.

[Docker Hub](https://hub.docker.com/r/datmanslo/ubuntu-snort3) · [Releases](https://github.com/datmanslo/ubuntu-snort3/releases/latest) · [Snort Manual](https://docs.snort.org/)

## Run with Docker

The image includes LibDAQ, Snort’s packet capture library. Check the Snort version and list the available capture modules.

```bash
docker run --rm datmanslo/ubuntu-snort3:latest --version
docker run --rm datmanslo/ubuntu-snort3:latest --daq-dir /usr/local/lib/daq --daq-list
```

To read a saved capture, put `traffic.pcap` in the current directory. This example mounts the file read-only and runs Snort without access to a live network.

```bash
docker run --rm --network none \
  --mount "type=bind,src=$PWD/traffic.pcap,dst=/traffic.pcap,readonly" \
  datmanslo/ubuntu-snort3:latest \
  --daq-dir /usr/local/lib/daq -r /traffic.pcap
```

Snort prints packet statistics when it finishes. To generate alerts, load a configuration and [detection rules](https://docs.snort.org/).

Use a version tag such as `3.13.3.0` to stay on one Snort version. Pin the image by digest if you need the same build on every host.

## Install on Ubuntu 26.04

Choose the [stable APT channel](https://github.com/datmanslo/ubuntu-snort3/releases/tag/apt-stable) for a native installation. APT installs the matching [LibDAQ](https://github.com/datmanslo/libdaq-builder) runtime and capture modules when you install Snort. If you already use this repository, skip to step 2.

| Package | Use |
| --- | --- |
| `snort3` | Run Snort with configuration files in `/etc/snort/`. |
| `libdaq3` and `libdaq3-modules` | Capture packets and read saved traffic. APT installs both automatically. |
| `libdaq3-dev` | Build applications against LibDAQ. |
| `snort3-dev` | Build extensions with the matching headers and libraries. |
| `snort3-dbgsym` | Debug the matching Snort executable and modules. |

<details>
<summary><strong>1. Add the Signed APT Repository</strong></summary>

Run the examples in Bash. You need `sudo`, `curl` and `gpg`. Confirm the public key fingerprint with the maintainer through an independent channel before trusting the key.

```bash
(
  set -euo pipefail
  base=https://github.com/datmanslo/ubuntu-snort3/releases/download
  channel=apt-stable
  fingerprint=746D30048C59AAF6B72373175890DB5B260A37F8
  key=$(mktemp)
  trap 'rm -f "$key"' EXIT
  curl -fsSL "$base/$channel/snort3.gpg" -o "$key"
  actual=$(gpg --show-keys --with-colons "$key" | awk -F: '$1=="fpr" && !seen++ {print $10}')
  [[ "$actual" == "$fingerprint" ]] || { echo "Unexpected signing key" >&2; exit 1; }
  sudo install -Dm644 "$key" /etc/apt/keyrings/snort3.gpg
  echo "deb [signed-by=/etc/apt/keyrings/snort3.gpg,$fingerprint] $base/ $channel/" |
    sudo tee /etc/apt/sources.list.d/snort3.list
)
```

For pre-release testing, set `channel=apt-testing` instead. The [APT workflow](.github/workflows/apt.yml) promotes the same package versions and checksums to stable after both architectures pass installation and configuration checks.

</details>

### 2. Install Snort

```bash
sudo apt-get update --error-on=any
sudo apt-get install snort3
```

For development, install `snort3-dev` and `libdaq3-dev`. Add `snort3-dbgsym` if you need debug symbols.

<details>
<summary><strong>3. Check the Installation</strong></summary>

```bash
snort --version
case "$(dpkg --print-architecture)" in
  amd64) triplet=x86_64-linux-gnu ;;
  arm64) triplet=aarch64-linux-gnu ;;
esac
snort --daq-dir "/usr/lib/$triplet/daq" --daq-list
snort -T --daq-dir "/usr/lib/$triplet/daq" -c /etc/snort/snort.lua
```

The last command checks the configuration without starting packet capture. Look for `Snort successfully validated the configuration`.

</details>

### Upgrade or Roll Back

Back up `/etc/snort/` and repeat steps 2 and 3. APT resolves the matching LibDAQ revision. Include any installed development or debug packages in the same transaction. Validate your configuration before restarting capture.

To roll back, select a retained [signed release](https://github.com/datmanslo/ubuntu-snort3/releases), verify its files and restore its matching LibDAQ packages. Use `sudo apt-get install --allow-downgrades` with the local package files for your architecture.

## Verify a Release

<details>
<summary><strong>Check the Signature, Build Provenance and File Checksums</strong></summary>

Download all assets from one signed Snort release into an empty directory. Run these commands there with [Cosign](https://github.com/sigstore/cosign) and the [GitHub CLI](https://cli.github.com/).

```bash
(
  set -euo pipefail
  repo=datmanslo/ubuntu-snort3
  workflow="$repo/.github/workflows/build-and-publish.yml"
  cosign verify-blob --bundle SHA256SUMS.sigstore.json \
    --certificate-identity "https://github.com/$workflow@refs/heads/main" \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com SHA256SUMS
  gh attestation verify SHA256SUMS --repo "$repo" \
    --bundle provenance.jsonl --signer-workflow "$workflow"
  sha256sum --strict -c SHA256SUMS
)
```

The [build workflow](.github/workflows/build-and-publish.yml) records source revisions in `versions.lock.json`. Each `sbom-*.cdx.json` file lists the components Trivy detected in one runtime image. The inventory can omit software built from source. Scanner failures and fixable HIGH or CRITICAL findings block publication.

</details>

## Build from Source

From a checkout of this repository, use Docker with BuildKit to build and run a local image.

```bash
docker build -t ubuntu-snort3:local .
docker run --rm ubuntu-snort3:local --version
```

Pass `--build-arg SNORT_VERSION=3.13.3.0` to select a Snort tag. See the [Dockerfile](Dockerfile) for the LibDAQ, LibML, OpenAppID and Ubuntu defaults.
