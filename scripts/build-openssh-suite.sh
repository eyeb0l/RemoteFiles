#!/bin/bash
# Builds one pinned OpenSSH portable release into a private prefix for `scripts/test-openssh.sh`'s
# matched-suite mode (REMOTEFILES_OPENSSH_SUITE). Nothing is installed system-wide, no host key is
# generated and no existing SSH configuration is read. This is the only step that uses the network:
# it fetches the release tarball and refuses it unless its SHA-256 is the one pinned below.
set -euo pipefail
umask 077
repo="$(cd "$(dirname "$0")/.." && pwd -P)"
version="${1:-10.6p2}"
flags=""
case "$version" in
  # Both releases are signed by the OpenSSH release key (7168B983815A5EEF59A4ADFD2A3F414E736060BA).
  # The matched suite; its tree is tag V_10_6_P2, commit d449e662b6b8b8cb20e852d8084c269af1c5e8f1.
  10.6p2) sha256=9ae44872090cf2f06b3cf9ff147e7f16f309671340763ed2f99248398ae29d5b ;;
  # The release before it, which has no ssh-mldsa44-ed25519: a server for refusals (REMOTEFILES_OPENSSH_PREVIOUS).
  # Tag V_10_5_P1, commit f11c902f8b6026d68f980b8b14b7fd75f6f95d5f. It assumes a Seatbelt profile that
  # current SDKs no longer declare. 10.6 checks for it and, as macOS fails its rlimit check too, builds
  # with no pre-authentication sandbox; the same is chosen here by hand for this loopback-only server.
  10.5p1) sha256=d44d28a839ea9daf969cc69150fde59910b2b39361dad81a3bd6cbd19218db11; flags=--with-sandbox=no ;;
  *) echo "No pinned checksum for OpenSSH $version; add one to $0 after verifying its release signature." >&2; exit 2 ;;
esac
prefix="${REMOTEFILES_OPENSSH_PREFIX:-$repo/.build/openssh-suite/$version}"
openssl_dir="${REMOTEFILES_OPENSSH_SSL_DIR:-$(brew --prefix openssl@3 2>/dev/null || true)}"
# The app needs AES-GCM, which OpenSSH takes from OpenSSL; its internal crypto has none.
if [ -z "$openssl_dir" ] || [ ! -f "$openssl_dir/include/openssl/evp.h" ]; then
  echo "OpenSSL 3 headers not found. Install openssl@3 or set REMOTEFILES_OPENSSH_SSL_DIR." >&2; exit 2
fi
if [ -x "$prefix/sbin/sshd" ] && [ "$("$prefix/sbin/sshd" -V 2>&1 | cut -d, -f1)" = "OpenSSH_$version" ]; then
  echo "OpenSSH $version is already built in $prefix"; exit 0
fi
# The install below replaces the whole prefix, so it must be one this script made, or empty.
if [ -e "$prefix" ] && [ ! -f "$prefix/PROVENANCE" ] && [ -n "$(ls -A "$prefix" 2>/dev/null || echo unreadable)" ]; then
  echo "$prefix exists and has no PROVENANCE, so this script did not make it. Nothing was built or deleted." >&2; exit 2
fi
work="$(mktemp -d /private/tmp/remotefiles-openssh-build.XXXXXX)"
trap 'rm -rf "$work"' EXIT INT TERM
tarball="$work/openssh-$version.tar.gz"
if [ -n "${REMOTEFILES_OPENSSH_TARBALL:-}" ]; then
  cp "$REMOTEFILES_OPENSSH_TARBALL" "$tarball"
else
  curl -fsSL --max-time 300 -o "$tarball" "https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-$version.tar.gz"
fi
actual="$(shasum -a 256 "$tarball" | cut -d' ' -f1)"
if [ "$actual" != "$sha256" ]; then
  echo "openssh-$version.tar.gz has SHA-256 $actual, not the pinned $sha256. Nothing was built." >&2; exit 1
fi
tar -xzf "$tarball" -C "$work"
cd "$work/openssh-$version"
# No PAM, Kerberos, security-key middleware or lastlog: the fixture authenticates with keys only.
./configure --prefix="$prefix" --sysconfdir="$prefix/etc" --with-privsep-path="$prefix/empty" \
  --with-pid-dir="$prefix/run" --with-ssl-dir="$openssl_dir" --without-pam --without-kerberos5 \
  --disable-security-key --disable-lastlog --disable-utmp --disable-utmpx --disable-wtmp --disable-wtmpx \
  --disable-strip $flags ${REMOTEFILES_OPENSSH_CONFIGURE_FLAGS:-} > "$work/configure.log" 2>&1 || {
    tail -n 40 "$work/configure.log" >&2; exit 1; }
make -j"$(sysctl -n hw.ncpu)" > "$work/make.log" 2>&1 || { tail -n 40 "$work/make.log" >&2; exit 1; }
# install-nokeys: no host keys are generated and the installed configuration is never used.
rm -rf "$prefix"
mkdir -p "$prefix/run"
: > "$prefix/PROVENANCE"  # marks an interrupted install as replaceable; filled in below
make install-nokeys >> "$work/make.log" 2>&1 || { tail -n 40 "$work/make.log" >&2; exit 1; }
built="$("$prefix/sbin/sshd" -V 2>&1 | cut -d, -f1)"
if [ "$built" != "OpenSSH_$version" ]; then echo "Built $built, expected OpenSSH_$version." >&2; exit 1; fi
printf 'version=%s\ntarball_sha256=%s\nopenssl=%s\nbuilt=%s\n' "$version" "$sha256" \
  "$("$openssl_dir/bin/openssl" version 2>/dev/null || echo unknown)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$prefix/PROVENANCE"
echo "Built $("$prefix/sbin/sshd" -V 2>&1) in $prefix"
