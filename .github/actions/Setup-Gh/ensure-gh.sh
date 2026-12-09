#!/usr/bin/env bash
# Make the GitHub CLI (`gh`) available to the rest of the job.
#
# The static runners (BUILD_MT2_RUNNER_GROUP) have gh installed; the dynamic
# runners (CICD_BUILD_RUNNER_GROUP) do not. The shared actions that call gh run
# this first, so a job works on either. Already installed -> do nothing.
# Otherwise download a PINNED release into $RUNNER_TEMP, verify its sha256
# against the checksums file the release publishes, and put it on PATH for
# this step and every later step of the job ($GITHUB_PATH).
#
# Pinned, not "latest": resolving latest costs an unauthenticated API call, and
# every runner shares one proxy IP, so those calls hit GitHub's rate limit.
# Raise GH_CLI_VERSION deliberately. Measured 2026-12-08 on a dynamic runner:
# the 15 MB download takes ~4 s through the proxy.
set -euo pipefail

GH_CLI_VERSION="${GH_CLI_VERSION:-2.106.1}"

if command -v gh >/dev/null 2>&1; then
  echo "gh already installed: $(command -v gh) ($(gh --version | head -1))"
  exit 0
fi

case "$(uname -m)" in
  x86_64) arch=amd64 ;;
  aarch64 | arm64) arch=arm64 ;;
  *) echo "::error::Setup-Gh: unsupported architecture $(uname -m)"; exit 1 ;;
esac

name="gh_${GH_CLI_VERSION}_linux_${arch}"
dest="${RUNNER_TEMP:?RUNNER_TEMP is not set}/gh-cli"
base="https://github.com/cli/cli/releases/download/v${GH_CLI_VERSION}"

# Through the proxy (Zscaler): fail a stalled connection instead of hanging
# until the job's own timeout, and retry resets, truncated transfers and
# block pages too (plain --retry covers only timeouts and HTTP 408/429/5xx).
# A normal download takes ~4 s.
CURL_OPTS=(-fsSL --connect-timeout 15 --max-time 120 --retry 3 --retry-delay 5)
# --retry-all-errors needs curl 7.71+; an older curl would reject the whole command.
if curl --help all 2>/dev/null | grep -q -- "--retry-all-errors"; then CURL_OPTS+=(--retry-all-errors); fi

if [ ! -x "${dest}/${name}/bin/gh" ]; then
  mkdir -p "$dest"
  echo "gh not found; downloading ${name}.tar.gz"
  curl "${CURL_OPTS[@]}" -o "${dest}/${name}.tar.gz" "${base}/${name}.tar.gz"
  curl "${CURL_OPTS[@]}" -o "${dest}/checksums.txt" "${base}/gh_${GH_CLI_VERSION}_checksums.txt"
  (cd "$dest" && grep " ${name}.tar.gz\$" checksums.txt | sha256sum -c -) \
    || { echo "::error::Setup-Gh: checksum mismatch for ${name}.tar.gz"; exit 1; }
  tar -xzf "${dest}/${name}.tar.gz" -C "$dest"
fi

echo "${dest}/${name}/bin" >> "${GITHUB_PATH:?GITHUB_PATH is not set}"
echo "gh installed: $("${dest}/${name}/bin/gh" --version | head -1)"
