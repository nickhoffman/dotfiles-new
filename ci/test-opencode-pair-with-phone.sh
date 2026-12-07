#!/usr/bin/env bash
# Tests ~/.local/bin/opencode_pair_with_phone against stub opencode, tailscale
# and qrencode commands. Needs only stock macOS.
#   test-opencode-pair-with-phone.sh
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
source "$here/assert-lib.sh"
script="$here/../home/dot_local/bin/executable_opencode_pair_with_phone"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stubs="$work/bin"
mkdir -p "$stubs"

# opencode: records its arguments, prints $PAIR_OUTPUT, sleeps $PAIR_SLEEP,
# then exits with $PAIR_STATUS.
cat > "$stubs/opencode" <<'EOF'
#!/bin/bash
echo "$*" > "$WORK/opencode-args"
printf '%b' "$PAIR_OUTPUT"
sleep "${PAIR_SLEEP:-0}"
exit "${PAIR_STATUS:-0}"
EOF
# tailscale: prints $TAILSCALE_JSON for `tailscale status --json`.
cat > "$stubs/tailscale" <<'EOF'
#!/bin/bash
[ "$*" = 'status --json' ] || { echo "unexpected: tailscale $*" >&2; exit 2; }
printf '%s\n' "$TAILSCALE_JSON"
EOF
# qrencode: records its arguments and prints a placeholder.
cat > "$stubs/qrencode" <<'EOF'
#!/bin/bash
echo "$*" > "$WORK/qrencode-args"
echo '[QR CODE]'
EOF
chmod +x "$stubs"/*

local_link='http://127.0.0.1:49374/auth/connect/abc_DEF-123'
phone_link='https://laptop.tail1234.ts.net/auth/connect/abc_DEF-123'
tailnet_json='{"Self":{"DNSName":"laptop.tail1234.ts.net.","HostName":"laptop"}}'

run() { # runs the script with the stubs; output in $out, exit status in $status
  rm -f "$work/opencode-args" "$work/qrencode-args"
  out=$(env WORK="$work" PATH="$stubs:/usr/bin:/bin" OPENCODE_PAIR_TIMEOUT=3 \
    PAIR_OUTPUT="${PAIR_OUTPUT-}" PAIR_SLEEP="${PAIR_SLEEP-0}" PAIR_STATUS="${PAIR_STATUS-0}" \
    TAILSCALE_JSON="${TAILSCALE_JSON-}" bash "$script" 2>&1 < /dev/null)
  status=$?
  echo "$out" > "$work/out"
}
has() { grep -qF -- "$1" "$work/out"; }
lacks() { ! grep -qF -- "$1" "$work/out"; }
file_is() { [ "$(cat "$1")" = "$2" ] || { echo "  $1: $(cat "$1")" >&2; return 1; }; }

echo '== Pairs through the Tailscale hostname'
PAIR_OUTPUT="Scan this QR code\n$local_link\nExpires in 5 minutes\n" TAILSCALE_JSON="$tailnet_json" run
check 'exits 0' test "$status" -eq 0
check 'runs opencode pair without --remote' file_is "$work/opencode-args" 'pair'
check 'prints the link with the Tailscale hostname' has "$phone_link"
check 'makes a terminal QR code of that link' file_is "$work/qrencode-args" "-t ansiutf8 $phone_link"
check 'prints the QR code' has '[QR CODE]'
check "doesn't print the 127.0.0.1 link" lacks '127.0.0.1'
check 'says to scan it with the OpenCode app, not the Camera' has 'OpenCode app'

echo '== Reads a link wrapped in terminal colours'
PAIR_OUTPUT="\033[1m$local_link\033[0m\n" TAILSCALE_JSON="$tailnet_json" run
check 'exits 0' test "$status" -eq 0
check 'makes a QR code of the clean link' file_is "$work/qrencode-args" "-t ansiutf8 $phone_link"

echo '== Waits for an opencode pair that keeps running after printing the link'
PAIR_OUTPUT="$local_link\n" PAIR_SLEEP=1 TAILSCALE_JSON="$tailnet_json" run
check 'exits 0' test "$status" -eq 0
check 'prints the link' has "$phone_link"

echo '== Fails when opencode pair fails'
PAIR_OUTPUT='Error: service is not running\n' PAIR_STATUS=1 TAILSCALE_JSON="$tailnet_json" run
check 'exits non-zero' test "$status" -ne 0
check "shows opencode's error" has 'service is not running'
check 'suggests starting the service' has 'opencode service start'
check 'makes no QR code' test ! -e "$work/qrencode-args"

echo '== Fails when opencode pair prints no link'
PAIR_OUTPUT='Something unexpected\n' TAILSCALE_JSON="$tailnet_json" run
check 'exits non-zero' test "$status" -ne 0
check "shows opencode's output" has 'Something unexpected'
check 'makes no QR code' test ! -e "$work/qrencode-args"

echo '== Gives up when opencode pair hangs without a link'
start=$(date +%s)
PAIR_OUTPUT='Starting...\n' PAIR_SLEEP=30 TAILSCALE_JSON="$tailnet_json" run
check 'exits non-zero' test "$status" -ne 0
check 'stops after OPENCODE_PAIR_TIMEOUT' test $(( $(date +%s) - start )) -lt 10

echo '== Fails when Tailscale has no MagicDNS name'
PAIR_OUTPUT="$local_link\n" TAILSCALE_JSON='{"Self":{"DNSName":""}}' run
check 'exits non-zero' test "$status" -ne 0
check 'says so' has 'Tailscale'
check "doesn't run opencode pair, so no link is wasted" test ! -e "$work/opencode-args"

echo '== Fails when qrencode is missing'
rm "$stubs/qrencode"
PAIR_OUTPUT="$local_link\n" TAILSCALE_JSON="$tailnet_json" run
check 'exits non-zero' test "$status" -ne 0
check 'says how to install it' has 'brew install qrencode'
check "doesn't run opencode pair, so no link is wasted" test ! -e "$work/opencode-args"

finish
