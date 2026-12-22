#!/bin/bash
# Runs an independent, loopback-only OpenSSH fixture. Never reads existing SSH keys/config.
#
# By default the fixture is the system's OpenSSH on fixed ports. REMOTEFILES_OPENSSH_SUITE=10.6p2
# instead uses one privately built release (docs/DEVELOPMENT.md) for every OpenSSH
# program, and runs the fixture and the given command in a sandbox with no network beyond loopback.
# That mode fails, rather than falling back to the system's OpenSSH, when the suite is missing.
# REMOTEFILES_OPENSSH_PREVIOUS=10.5p1 adds the release before it, for tests of what an older server
# refuses and of the superseded key it generates. The fixture's own servers stay on the suite.
set -euo pipefail
umask 077
repo="$(cd "$(dirname "$0")/.." && pwd)"
suite="${REMOTEFILES_OPENSSH_SUITE:-}"
previous="${REMOTEFILES_OPENSSH_PREVIOUS:-}"
policy="${REMOTEFILES_TEST_USER_AUTH:-conventional}"
if [ -n "$previous" ]; then
  if [ -z "$suite" ]; then echo "REMOTEFILES_OPENSSH_PREVIOUS needs REMOTEFILES_OPENSSH_SUITE=10.6p2." >&2; exit 2; fi
  case "$previous" in
    10.5p1) ;;
    *) echo "REMOTEFILES_OPENSSH_PREVIOUS=$previous is not a pinned OpenSSH release. Supported: 10.5p1." >&2; exit 2 ;;
  esac
  previous_prefix="${REMOTEFILES_OPENSSH_PREVIOUS_PREFIX:-$repo/.build/openssh-suite/$previous}"
  for tool in bin/ssh-keygen sbin/sshd libexec/sshd-session libexec/sshd-auth; do
    if [ ! -x "$previous_prefix/$tool" ]; then
      echo "OpenSSH $previous was requested, but $previous_prefix/$tool is missing. Build $previous first: see 'Matched OpenSSH suite' in docs/DEVELOPMENT.md." >&2
      exit 2
    fi
  done
  version="$("$previous_prefix/sbin/sshd" -V 2>&1 | head -n 1)"
  case "$version" in
    "OpenSSH_$previous,"*) ;;
    *) echo "OpenSSH $previous was requested, but $previous_prefix/sbin/sshd reports: $version" >&2; exit 2 ;;
  esac
fi
keygen=ssh-keygen
sshd=/usr/sbin/sshd
sftp_server=/usr/libexec/sftp-server
if [ -n "$suite" ]; then
  case "$suite" in
    10.6p2) ;;
    *) echo "REMOTEFILES_OPENSSH_SUITE=$suite is not a pinned OpenSSH suite. Supported: 10.6p2." >&2; exit 2 ;;
  esac
  prefix="${REMOTEFILES_OPENSSH_PREFIX:-$repo/.build/openssh-suite/$suite}"
  keygen="$prefix/bin/ssh-keygen"; sshd="$prefix/sbin/sshd"; sftp_server="$prefix/libexec/sftp-server"
  for tool in "$keygen" "$sshd" "$sftp_server" "$prefix/bin/ssh" "$prefix/libexec/sshd-session" "$prefix/libexec/sshd-auth"; do
    if [ ! -x "$tool" ]; then
      echo "OpenSSH $suite was requested, but $tool is missing. Build $suite first: see 'Matched OpenSSH suite' in docs/DEVELOPMENT.md." >&2
      exit 2
    fi
  done
  for tool in "$sshd" "$prefix/bin/ssh"; do
    version="$("$tool" -V 2>&1 | head -n 1)"
    case "$version" in
      "OpenSSH_$suite,"*) ;;
      *) echo "OpenSSH $suite was requested, but $tool reports: $version" >&2; exit 2 ;;
    esac
  done
  if ! "$prefix/bin/ssh" -Q key | grep -qx 'ssh-mldsa44-ed25519'; then
    echo "The OpenSSH $suite suite at $prefix has no ssh-mldsa44-ed25519 keys." >&2; exit 2
  fi
  if [ "${REMOTEFILES_OPENSSH_SANDBOXED:-}" != "$$" ]; then
    # Everything from here on, the given command included, runs without network access beyond
    # loopback, and cannot ask the system resolver to look a name up on its behalf.
    profile='(version 1)
(allow default)
(deny network*)
(allow network-outbound (remote ip "localhost:*"))
(allow network-outbound (remote unix-socket))
(allow network-inbound (local ip "localhost:*"))
(allow network-bind (local ip "localhost:*"))
(allow network-bind (local unix-socket))
(deny network-outbound (remote unix-socket (path-literal "/private/var/run/mDNSResponder")))
(deny mach-lookup (global-name "com.apple.dnssd.service"))'
    # exec keeps this process ID, which is how the sandboxed copy knows it need not start another.
    REMOTEFILES_OPENSSH_SANDBOXED="$$" exec /usr/bin/sandbox-exec -p "$profile" "$0" "$@"
  fi
  # A connect() on a datagram socket sends nothing, so this check is silent even if it were allowed.
  if ! /usr/bin/perl -MSocket -MErrno -e 'socket(my $s, PF_INET, SOCK_DGRAM, 0) or exit 2;
      exit(connect($s, sockaddr_in(9, inet_aton("192.0.2.1"))) ? 1 : $!{EPERM} ? 0 : 3)'; then
    echo 'The fixture sandbox does not block network egress; refusing to run.' >&2; exit 2
  fi
  unset SSH_AUTH_SOCK SSH_AGENT_PID SSH_ASKPASS SSH_ASKPASS_REQUIRE
fi
case "$policy" in
  conventional) ;;
  upstream-defaults|composite-only)
    if [ -z "$suite" ]; then
      echo "REMOTEFILES_TEST_USER_AUTH=$policy needs REMOTEFILES_OPENSSH_SUITE=10.6p2." >&2; exit 2
    fi ;;
  *) echo "REMOTEFILES_TEST_USER_AUTH must be conventional, upstream-defaults or composite-only." >&2; exit 2 ;;
esac
fixture="$(mktemp -d /private/tmp/remotefiles-openssh.XXXXXX)"
server_pid=""
jump_pid=""
logger_pid=""
cleanup() {
  if [ -n "$jump_pid" ]; then kill "$jump_pid" 2>/dev/null || true; wait "$jump_pid" 2>/dev/null || true; fi
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; fi
  # With sshd stopped, ask the timestamping follower to drain the log to its end and exit.
  # It ignores the process-group INT/TERM a timed-out runner sends; bound the wait, then kill it.
  drained=0
  if [ -n "$logger_pid" ]; then
    : > "$fixture/sshd.stop"
    for ((i=0; i<50; i++)); do kill -0 "$logger_pid" 2>/dev/null || break; sleep 0.1; done
    kill -KILL "$logger_pid" 2>/dev/null || true
    if wait "$logger_pid" 2>/dev/null; then drained=1; fi
  fi
  # REMOTEFILES_SSHD_LOG keeps the complete server log as evidence: a client-side
  # transport error alone cannot show whether the server or the client ended a session.
  # If the follower did not finish, keep the complete raw log rather than a partial copy.
  if [ -n "${REMOTEFILES_SSHD_LOG:-}" ]; then
    if [ "$drained" = 1 ]; then cp "$fixture/sshd-timestamped.log" "$REMOTEFILES_SSHD_LOG" 2>/dev/null || true
    elif [ -f "$fixture/sshd.log" ]; then cp "$fixture/sshd.log" "$REMOTEFILES_SSHD_LOG" 2>/dev/null || true; fi
  fi
  if [ -n "${REMOTEFILES_SSHD_LOG:-}" ] && [ -f "$fixture/jump-sshd.log" ]; then cp "$fixture/jump-sshd.log" "${REMOTEFILES_SSHD_LOG%.log}-jump.log" 2>/dev/null || true; fi
  # Versions, policies and ports of a suite run; it holds no key material.
  if [ -n "${REMOTEFILES_OPENSSH_EVIDENCE:-}" ] && [ -f "$fixture/suite-evidence.txt" ]; then cp "$fixture/suite-evidence.txt" "$REMOTEFILES_OPENSSH_EVIDENCE" 2>/dev/null || true; fi
  rm -rf "$fixture"
}
trap cleanup EXIT INT TERM
if [ -n "$suite" ]; then
  # OpenSSH's own programs get an empty home, so no existing key, configuration or known host is read.
  mkdir "$fixture/home"
  export HOME="$fixture/home"
  # Private ports the system is not using, rather than fixed ones another fixture may hold.
  free_port() {
    /usr/bin/perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => 0, Listen => 1) or die $!;
      my $p = $s->sockport; die "port $p is not private\n" if $p < 49152; print $p'
  }
  port="${REMOTEFILES_TEST_PORT:-$(free_port)}"
  jump_port="${REMOTEFILES_TEST_JUMP_PORT:-$(free_port)}"
else
  port="${REMOTEFILES_TEST_PORT:-22222}"
  jump_port="${REMOTEFILES_TEST_JUMP_PORT:-$((port + 1))}"
fi
"$keygen" -q -t ed25519 -N '' -f "$fixture/host"
"$keygen" -q -t ed25519 -N '' -f "$fixture/jump-host"
"$keygen" -q -t ed25519 -N '' -f "$fixture/jump-key"
"$keygen" -q -t ed25519 -N '' -f "$fixture/plain"
"$keygen" -q -t ed25519 -N 'fixture-passphrase' -f "$fixture/encrypted"
# One round more than the app accepts; `encrypted` above has whatever this ssh-keygen writes by default.
"$keygen" -q -t ed25519 -a 33 -N 'fixture-passphrase' -f "$fixture/unsupported"
cat "$fixture/plain.pub" "$fixture/encrypted.pub" > "$fixture/authorized_keys"
# Runtime-only identities exercise every imported algorithm without checking private fixtures in.
for spec in rsa:2048 ecdsa:256 ecdsa:384 ecdsa:521; do
  kind="${spec%:*}"; bits="${spec#*:}"
  for protection in plain encrypted; do
    passphrase=''; if [ "$protection" = encrypted ]; then passphrase='fixture-passphrase'; fi
    name="$fixture/$kind-$bits-$protection"
    "$keygen" -q -t "$kind" -b "$bits" -a 4 -N "$passphrase" -f "$name"
    cat "$name.pub" >> "$fixture/authorized_keys"
  done
done
if [ -n "$suite" ]; then
  # Composite identities exist only here and only for this run. composite-encrypted takes the
  # release's default passphrase protection, with no rounds chosen for it; composite-rounds-16 has
  # the 16 rounds the app's other encrypted fixtures use.
  "$keygen" -q -t mldsa44-ed25519 -N '' -C 'fixture composite' -f "$fixture/composite-plain"
  "$keygen" -q -t mldsa44-ed25519 -N 'fixture-passphrase' -C 'fixture composite encrypted' -f "$fixture/composite-encrypted"
  "$keygen" -q -t mldsa44-ed25519 -a 16 -N 'fixture-passphrase' -C 'fixture composite 16 rounds' -f "$fixture/composite-rounds-16"
  "$keygen" -q -t mldsa44-ed25519 -N '' -C 'fixture composite bastion' -f "$fixture/composite-jump"
  "$keygen" -q -t mldsa44-ed25519 -N '' -C 'fixture composite unauthorised' -f "$fixture/composite-unauthorised"
  for name in composite-plain composite-encrypted composite-rounds-16 composite-jump composite-unauthorised; do
    "$keygen" -l -E sha256 -f "$fixture/$name.pub" > "$fixture/$name.fingerprint"
  done
  cat "$fixture/composite-plain.pub" "$fixture/composite-encrypted.pub" "$fixture/composite-rounds-16.pub" > "$fixture/composite_authorized_keys"
  if [ "$policy" = composite-only ]; then
    cp "$fixture/composite_authorized_keys" "$fixture/authorized_keys"
  else
    cat "$fixture/composite_authorized_keys" >> "$fixture/authorized_keys"
  fi
  if [ -n "$previous" ]; then
    # What `-t mldsa44-ed25519` meant before 10.6: the experimental ssh-mldsa44-ed25519@openssh.com.
    "$previous_prefix/bin/ssh-keygen" -q -t mldsa44-ed25519 -N '' -C 'fixture superseded' -f "$fixture/superseded-plain"
    "$previous_prefix/bin/ssh-keygen" -q -t mldsa44-ed25519 -N 'fixture-passphrase' -C 'fixture superseded encrypted' -f "$fixture/superseded-encrypted"
  fi
  # The host keys tests pin come from the private halves, not from what a listener presents.
  "$keygen" -y -f "$fixture/host" > "$fixture/host-pinned.pub"
  "$keygen" -y -f "$fixture/jump-host" > "$fixture/jump-host-pinned.pub"
fi
mkdir -p "$fixture/files/empty" "$fixture/files/thousand" "$fixture/files/docs"
printf '# Fixture report\n\nRead over independent OpenSSH.\n' > "$fixture/files/report.md"
awk 'BEGIN { print "# Representative agent report\n"; for (i=0;i<1600;i++) print "- Measurement " i ": the remote preview reads Markdown, keeps useful cached content, and refreshes on demand." }' > "$fixture/files/large-report.md"
printf 'hello\n' > "$fixture/files/Unicode café.txt"
printf 'hidden\n' > "$fixture/files/.hidden"
: > "$fixture/files/empty.txt"
printf 'restricted\n' > "$fixture/files/permission-denied.txt"
chmod 000 "$fixture/files/permission-denied.txt"
printf '\377\376\000' > "$fixture/files/binary.bin"
dd if=/dev/zero of="$fixture/files/oversized.txt" bs=1048576 count=3 2>/dev/null
ln -s report.md "$fixture/files/report-link.md"
printf '# Linked source\n' > "$fixture/files/docs/source.md"
printf 'outside fixture connection root\n' > "$fixture/outside.md"
ln -s "$fixture/outside.md" "$fixture/files/docs/escape.md"
ln -s "$fixture/outside.md" "$fixture/files/outside-export.txt"
ln -s "$fixture/files" "$fixture/root-alias"
printf 'é 東京\r\n\ttrailing spaces  \r\n' > "$fixture/files/original.txt"
for ((i=0; i<1000; i++)); do : > "$fixture/files/thousand/entry-$i.txt"; done
conventional_algorithms="${REMOTEFILES_TEST_PUBKEY_ALGORITHMS:-ssh-ed25519,rsa-sha2-512,rsa-sha2-256,ecdsa-sha2-nistp256,ecdsa-sha2-nistp384,ecdsa-sha2-nistp521}"
case "$policy" in
  conventional) accepted="PubkeyAcceptedAlgorithms $conventional_algorithms" ;;
  upstream-defaults) accepted="# PubkeyAcceptedAlgorithms is left at this release's default." ;;
  composite-only) accepted="PubkeyAcceptedAlgorithms ssh-mldsa44-ed25519" ;;
esac
subsystem="Subsystem sftp internal-sftp"
if [ -n "$suite" ]; then subsystem="Subsystem sftp internal-sftp -d $fixture/home"; fi
cat > "$fixture/sshd_config" <<CONFIG
Port $port
ListenAddress 127.0.0.1
HostKey $fixture/host
PidFile $fixture/sshd.pid
AuthorizedKeysFile $fixture/authorized_keys
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
$accepted
UsePAM no
PermitRootLogin no
AllowUsers $(id -un)
$subsystem
LogLevel VERBOSE
CONFIG
if [ -n "$suite" ]; then
  # A session may not run the account's own ~/.ssh/rc or take agent or X11 forwarding.
  printf 'PermitUserRC no\nAllowAgentForwarding no\nX11Forwarding no\n' >> "$fixture/sshd_config"
fi
# Tests deliberately abandon handshakes (host-key rejection, pre-auth cancellation). OpenSSH 9.8+
# penalises each one and, past 15 s of penalties, drops every new loopback connection, making
# later tests fail on earlier ones. Older sshd versions without the option keep their behaviour.
if "$sshd" -t -f "$fixture/sshd_config" -o PerSourcePenalties=no 2>/dev/null; then
  echo 'PerSourcePenalties no' >> "$fixture/sshd_config"
fi
# A second independent server is the bastion. It accepts only its own identity and can forward
# only to loopback fixture listeners; tests prove both host keys and both accounts are checked.
sed -e "s/^Port .*/Port $jump_port/" \
    -e "s|^HostKey .*|HostKey $fixture/jump-host|" \
    -e "s|^PidFile .*|PidFile $fixture/jump.pid|" \
    -e "s|^AuthorizedKeysFile .*|AuthorizedKeysFile $fixture/jump-key.pub|" \
    "$fixture/sshd_config" > "$fixture/jump_config"
printf '\nAllowTcpForwarding local\nPermitOpen 127.0.0.1:*\n' >> "$fixture/jump_config"
if [ -n "$suite" ]; then
  # The bastion keeps the conventional allowlist and its own Ed25519 key whatever the destination
  # accepts, so a run that restricts the destination to composite keys still has a control hop.
  grep -v -e '^PubkeyAcceptedAlgorithms ' -e '^# PubkeyAcceptedAlgorithms ' "$fixture/jump_config" > "$fixture/jump_config.next"
  printf 'PubkeyAcceptedAlgorithms %s\n' "${REMOTEFILES_TEST_JUMP_PUBKEY_ALGORITHMS:-$conventional_algorithms}" >> "$fixture/jump_config.next"
  mv "$fixture/jump_config.next" "$fixture/jump_config"
  effective() { "$sshd" -T -f "$1" -C "user=$(id -un),host=localhost,addr=127.0.0.1" | grep -iE '^(port|listenaddress|pubkeyauthentication|pubkeyacceptedalgorithms|passwordauthentication|kbdinteractiveauthentication|authenticationmethods|authorizedkeysfile|allowusers|permitrootlogin|permituserrc|allowagentforwarding|allowtcpforwarding|permitopen|subsystem|kexalgorithms|ciphers|hostkeyalgorithms) '; }
  {
    echo "suite: OpenSSH $suite at $prefix"
    echo "sshd: $("$sshd" -V 2>&1 | head -n 1)"
    echo "ssh: $("$prefix/bin/ssh" -V 2>&1 | head -n 1)"
    echo "ssh-keygen: $keygen"
    echo "sftp-server: $sftp_server"
    if [ -f "$prefix/PROVENANCE" ]; then sed 's/^/provenance: /' "$prefix/PROVENANCE"; fi
    if [ -n "$previous" ]; then
      echo "previous release: $("$previous_prefix/sbin/sshd" -V 2>&1 | head -n 1) at $previous_prefix"
      if [ -f "$previous_prefix/PROVENANCE" ]; then sed 's/^/previous provenance: /' "$previous_prefix/PROVENANCE"; fi
    fi
    echo "sandbox: network limited to loopback; egress check passed"
    echo "user authentication policy: $policy"
    echo "requested ports: destination $port, bastion $jump_port"
    echo "--- effective destination policy for $(id -un)"; effective "$fixture/sshd_config"
    echo "--- effective bastion policy for $(id -un)"; effective "$fixture/jump_config"
  } > "$fixture/suite-evidence.txt"
fi
TZ= "$sshd" -D -e -f "$fixture/jump_config" >> "$fixture/jump-sshd.log" 2>&1 &
jump_pid=$!
for ((i=0; i<30; i++)); do
  if ! kill -0 "$jump_pid" 2>/dev/null; then cat "$fixture/jump-sshd.log"; exit 1; fi
  if /usr/bin/nc -z 127.0.0.1 "$jump_port" 2>/dev/null; then break; fi
  sleep 0.1
done
# Tests read sshd.log directly (including assertions that lines are absent), so sshd writes it
# synchronously. A follower adds read-time timestamps (within 50 ms) to a separate evidence copy.
: > "$fixture/sshd.log"
# internal-sftp formats an ls -l line for every READDIR entry: two directory-service lookups and, with
# TZ unset or naming a zone, a reload of the zoneinfo file by strftime. Under a fresh CI simulator's
# boot load the 1,000-entry folder took over a minute. An empty TZ is UTC with no file to load; local
# listings were 3-5x faster with it, idle and under load. No test asserts the long names.
TZ= "$sshd" -D -e -f "$fixture/sshd_config" >> "$fixture/sshd.log" 2>&1 &
server_pid=$!
/usr/bin/perl -MPOSIX=strftime -MTime::HiRes=time,sleep -e '
  $SIG{INT} = $SIG{TERM} = "IGNORE";
  my ($in, $out, $stop) = @ARGV;
  open(my $r, "<", $in) or die "$in: $!"; open(my $w, ">", $out) or die "$out: $!"; select $w; $| = 1;
  while (1) {
    my $stopping = -e $stop;
    while (defined(my $line = <$r>)) {
      # Keep a partial line until sshd finishes writing it, unless the server has stopped.
      if ($line !~ /\n\z/ && !$stopping) { seek($r, -length($line), 1); last }
      my $t = time; printf "%s.%03dZ %s", strftime("%H:%M:%S", gmtime $t), ($t - int $t) * 1000, $line;
    }
    last if $stopping;
    sleep 0.05; seek($r, 0, 1);
  }' "$fixture/sshd.log" "$fixture/sshd-timestamped.log" "$fixture/sshd.stop" &
logger_pid=$!
for ((i=0; i<30; i++)); do
  if ! kill -0 "$server_pid" 2>/dev/null; then
    cat "$fixture/sshd.log"
    echo 'OpenSSH fixture could not start; no host settings were changed.' >&2
    exit 1
  fi
  if /usr/bin/nc -z 127.0.0.1 "$port" 2>/dev/null; then break; fi
  sleep 0.1
done
if [ -n "$suite" ]; then
  {
    echo "--- bound listeners"
    grep -h 'Server listening on' "$fixture/sshd.log" "$fixture/jump-sshd.log" || true
  } >> "$fixture/suite-evidence.txt"
  for bound in "$port" "$jump_port"; do
    if ! grep -qh "Server listening on 127.0.0.1 port $bound\." "$fixture/sshd.log" "$fixture/jump-sshd.log"; then
      echo "No fixture listener reports 127.0.0.1 port $bound." >&2; exit 1
    fi
  done
  sed 's/^/[openssh-suite] /' "$fixture/suite-evidence.txt" >&2
  # Tests take every OpenSSH program from the suite; without these they use the system's.
  export REMOTEFILES_OPENSSH_SUITE="$suite"
  export REMOTEFILES_OPENSSH_SSHD="$sshd"
  export REMOTEFILES_OPENSSH_KEYGEN="$keygen"
  export REMOTEFILES_OPENSSH_SFTP_SERVER="$sftp_server"
  export REMOTEFILES_TEST_USER_AUTH="$policy"
  if [ -n "$previous" ]; then export REMOTEFILES_OPENSSH_PREVIOUS_SSHD="$previous_prefix/sbin/sshd"; fi
fi
export REMOTEFILES_SFTP_FIXTURE="$fixture"
export REMOTEFILES_SFTP_PORT="$port"
export REMOTEFILES_SFTP_JUMP_PORT="$jump_port"
export REMOTEFILES_SFTP_USER="$(id -un)"
# xcodebuild forwards TEST_RUNNER_* into iOS XCTest processes (without prefix).
export TEST_RUNNER_REMOTEFILES_SFTP_FIXTURE="$REMOTEFILES_SFTP_FIXTURE"
export TEST_RUNNER_REMOTEFILES_SFTP_PORT="$REMOTEFILES_SFTP_PORT"
export TEST_RUNNER_REMOTEFILES_SFTP_JUMP_PORT="$jump_port"
export TEST_RUNNER_REMOTEFILES_SFTP_USER="$REMOTEFILES_SFTP_USER"
if [ "$#" -eq 0 ]; then
  # SwiftPM cannot start its own sandbox inside the fixture's.
  if [ -n "$suite" ]; then set -- swift test --disable-sandbox --filter CompositeIdentityOpenSSHTests
  else set -- swift test --filter SFTPIntegrationTests; fi
fi
if "$@"; then
  exit 0
else
  result=$?
  tail -n 60 "$fixture/sshd.log" >&2
  exit "$result"
fi
