#!/usr/bin/env bash
# Offline tests. A fake TV command and stubbed system tools stand in for
# everything outside the scripts, so nothing here touches a real TV or host.
#
#   tests/run.sh                    test this checkout
#   LG_BUDDY_ROOT=<dir> tests/run.sh   test the scripts and units of another one
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="${LG_BUDDY_ROOT:-$HERE}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/stubs"
export WORK PATH="$WORK/stubs:$PATH"

stub() { cat >"$WORK/stubs/$1"; chmod +x "$WORK/stubs/$1"; }

# The fake TV: $WORK/tv holds its state, or "unreachable".
stub faketv <<'EOF'
#!/usr/bin/env bash
shift 3 # -p DB IP
echo "$*" >>"$WORK/calls"
state="$(cat "$WORK/tv")"
[ "$state" = unreachable ] && exit 1
case "$1" in
  get_power_state) echo "{'returnValue': True, 'state': '$state'}" ;;
  power_off) [ -e "$WORK/refuse" ] && exit 1; echo "Active Standby" >"$WORK/tv"; echo None ;;
  *) echo "{'returnValue': True}" ;;
esac
EOF
# A wake packet turns the TV on, unless it is unreachable.
stub wakeonlan <<'EOF'
#!/usr/bin/env bash
echo wol >>"$WORK/calls"
grep -qx unreachable "$WORK/tv" || echo Active >"$WORK/tv"
EOF
stub systemctl <<'EOF'
#!/usr/bin/env bash
[ "$1" = list-jobs ] && cat "$WORK/jobs"
exit 0
EOF
stub journalctl <<<$'#!/bin/sh\nexit 0'
stub sleep <<<$'#!/bin/sh\nexit 0'
stub gdbus <<<$'#!/bin/sh\ncat "$WORK/signals"'
stub fake-lg-buddy <<<$'#!/bin/sh\necho "$*" >>"$WORK/calls"'

cat >"$WORK/env" <<EOF
TV_IP=192.0.2.1
TV_MAC=02:00:00:00:00:01
TV_INPUT=HDMI_2
PAIRING_DB=$WORK/pairing.db
BSCPYLGTV=$WORK/stubs/faketv
WOL_COUNT=1
INPUT_RETRIES=2
EOF
export LG_BUDDY_ENV="$WORK/env"

failures=0
start() { name="$1"; echo "$2" >"$WORK/tv"; : >"$WORK/calls"; : >"$WORK/jobs"; rm -f "$WORK/refuse"; }
run() { out="$("$ROOT/bin/lg-buddy" "$@" 2>&1)"; rc=$?; }
calls() { grep -cx -- "$1" "$WORK/calls"; }
check() { # check <description> <command...>
  local what="$1"; shift
  if "$@"; then echo "ok   - $name: $what"; else
    echo "FAIL - $name: $what"; failures=$((failures + 1))
    sed 's/^/         call: /' "$WORK/calls"; echo "         output: ${out:-}"
  fi
}
eq() { [ "$1" = "$2" ]; }
has() { [[ "$out" == *"$1"* ]]; }
lacks() { [[ "$out" != *"$1"* ]]; }

for target in reboot kexec soft-reboot; do
  start "$target" Active
  # Format of a real `systemctl list-jobs --no-legend --plain` during ExecStop.
  printf '%s\n' "1507 systemd-$target.service start waiting" "1506 $target.target start waiting" \
    "1590 lg-buddy.service stop running" >"$WORK/jobs"
  run off
  check "off is skipped" eq "$(calls power_off)" 0
  check "exits 0" eq "$rc" 0
done

start "shutdown" Active
printf '%s\n' "1506 poweroff.target start waiting" "1590 lg-buddy.service stop running" >"$WORK/jobs"
run off
check "off is sent" eq "$(calls power_off)" 1
check "exits 0" eq "$rc" 0

start "suspend (no shutdown jobs)" Active
run off
check "off is sent" eq "$(calls power_off)" 1

start "off, TV in standby" "Active Standby"
run off
check "nothing is sent" eq "$(calls power_off)" 0
check "exits 0" eq "$rc" 0

start "off, TV unreachable" unreachable
run off
check "exits non-zero" eq "$rc" 1
check "does not claim the TV is off" lacks "already off"

start "off, TV refuses" Active
touch "$WORK/refuse"
run off
check "exits non-zero" eq "$rc" 1

for cmd in on wake status; do
  start "$cmd, TV unreachable" unreachable
  run "$cmd"
  check "exits non-zero" eq "$rc" 1
done

start "wake, TV active" Active
run wake
check "the input is left alone" eq "$(calls 'set_input HDMI_2')" 0
check "no wake packet" eq "$(calls wol)" 0

start "wake, TV off" "Active Standby"
run wake
check "wake packet sent" eq "$(calls wol)" 1
check "input selected" eq "$(calls 'set_input HDMI_2')" 1

start "on, TV active" Active
run on
check "no wake packet" eq "$(calls wol)" 0
check "input selected once" eq "$(calls 'set_input HDMI_2')" 1

# KDE emits each signal on both object paths.
signal() { printf '%s: org.freedesktop.ScreenSaver.ActiveChanged (%s,)\n' /ScreenSaver "$1" /org/freedesktop/ScreenSaver "$1"; }
listen() { out="$(LG_BUDDY_BIN="$WORK/stubs/fake-lg-buddy" "$ROOT/bin/lg-buddy-unlock-listen" 2>&1)"; }

start "one lock and unlock" Active
{ signal true; signal false; } >"$WORK/signals"
listen
check "one on" eq "$(calls on)" 1

start "unlock when the listener started locked" Active
signal false >"$WORK/signals"
listen
check "one on" eq "$(calls on)" 1

start "two unlocks" Active
{ signal true; signal false; signal true; signal false; } >"$WORK/signals"
listen
check "two ons" eq "$(calls on)" 2

name="lg-buddy.service"; : >"$WORK/calls"; out=""
# shellcheck source=lg-buddy.env.example
db_dir="$(. "$HERE/lg-buddy.env.example" && dirname "$PAIRING_DB")"
check "stops before the example PAIRING_DB is unmounted" \
  grep -qxE "(Wants|Requires)MountsFor=$db_dir" "$ROOT/systemd/lg-buddy.service"

echo
if [ "$failures" -gt 0 ]; then echo "$failures check(s) failed"; exit 1; fi
echo "all checks passed"
