#!/usr/bin/env bash
set -euo pipefail

if [[ "${MAGISK_DISABLE_SCCACHE:-0}" == 1 ]]; then
  exit 0
fi

# Pin release assets to the vendor-published SHA-256 digests.
readonly SCCACHE_VERSION=v0.23.0

# $1=variant, $2=install_dir, $3=exe, $4=archive SHA-256
install_from_gh() {
  local variant=$1 install_dir=$2 exe=$3 expected_sha=$4
  local url="https://github.com/mozilla/sccache/releases/download/${SCCACHE_VERSION}/sccache-${SCCACHE_VERSION}-${variant}.tar.gz"
  local tmp
  tmp=$(mktemp -d "${install_dir}/.sccache-install.XXXXXX")
  (
    trap 'rm -f -- "$tmp/archive.tar.gz" "$tmp/$exe"; rmdir -- "$tmp"' EXIT
    curl --fail --location --silent --show-error "$url" --output "$tmp/archive.tar.gz"
    printf '%s  %s\n' "$expected_sha" "$tmp/archive.tar.gz" | sha256sum --check --status
    tar --force-local -xzf "$tmp/archive.tar.gz" --to-stdout --wildcards "*/$exe" > "$tmp/$exe"
    test -s "$tmp/$exe"
    chmod +x "$tmp/$exe"
    "$tmp/$exe" --version
    mv -f -- "$tmp/$exe" "$install_dir/$exe"
  )
}

case "${RUNNER_OS:-}" in
  macOS)
    brew install sccache
    ;;
  Linux)
    install_from_gh x86_64-unknown-linux-musl /usr/local/bin sccache \
      14a7dbbc66390341a5107c442d01e2c79b384d9730eaa5e480c7fbb75133fecb
    ;;
  Windows)
    install_from_gh x86_64-pc-windows-msvc "$USERPROFILE/.cargo/bin" sccache.exe \
      46af930d69ee37e5a2153813d726b77597517c77a01d0744c56e2d19a4e7bc9d
    ;;
  *)
    echo "Unsupported sccache runner: ${RUNNER_OS:-unset}" >&2
    exit 1
    ;;
esac
