#!/usr/bin/env bash
# Offline tests. A fake TV command and stubbed system tools stand in for
# everything outside the scripts, so nothing here touches a real TV or host.
#
#   tests/run.sh                    test this checkout
#   LG_BUDDY_ROOT=<dir> tests/run.sh   test the scripts and units of another one
#
# until_true takes an expression to evaluate later.
# shellcheck disable=SC2016
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="${LG_BUDDY_ROOT:-$HERE}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/stubs"
REAL_TIMEOUT="$(command -v timeout)"
export WORK REAL_TIMEOUT PATH="$WORK/stubs:$PATH"

stub() { cat >"$WORK/stubs/$1"; chmod +x "$WORK/stubs/$1"; }

# The fake TV: $WORK/tv holds its state, or one that gives no answer:
# "unreachable", "silent" (until it is woken) or "hanging" (same, but it accepts
# the connection). $WORK/drop holds how many connections fail first.
stub faketv <<'EOF'
#!/usr/bin/env bash
shift 3 # -p DB IP
echo "$*" >>"$WORK/calls"
state="$(cat "$WORK/tv")"
[ "$state" = hanging ] && exec tail -f /dev/null
drop="$(cat "$WORK/drop" 2>/dev/null || echo 0)"
if [ "$drop" -gt 0 ] || [ "$state" = unreachable ] || [ "$state" = silent ]; then
  echo $((drop - 1)) >"$WORK/drop"
  # Like bscpylgtv: a traceback on stderr, connection attempts on stdout.
  printf '%s\n' "Traceback (most recent call last):" '  File "x.py", line 1, in <module>' \
    "ConnectionRefusedError: [Errno 111] Connect call failed ('192.0.2.1', 3001)" >&2
  echo "Connection attempt: 2"
  exit 1
fi
case "$1" in
  get_power_state) echo "{'returnValue': True, 'state': '$state'}" ;;
  power_off) [ -e "$WORK/refuse" ] && { cat "$WORK/refuse" >&2; exit 1; }; echo "Active Standby" >"$WORK/tv"; echo None ;;
  *) echo "{'returnValue': True}" ;;
esac
EOF
# A wake packet turns the TV on, unless it is unreachable or the packet is lost.
stub wakeonlan <<'EOF'
#!/usr/bin/env bash
echo wol >>"$WORK/calls"
[ -e "$WORK/wol-lost" ] && exit 0
grep -qx unreachable "$WORK/tv" || cat "$WORK/wakes-to" >"$WORK/tv" 2>/dev/null || echo Active >"$WORK/tv"
EOF
stub systemctl <<'EOF'
#!/usr/bin/env bash
[ "$1" = list-jobs ] && cat "$WORK/jobs"
exit 0
EOF
# The journal. Without this stub, test runs would write to the real one.
stub logger <<'EOF'
#!/usr/bin/env bash
[ -e "$WORK/no-logger" ] && { echo "logger: no socket" >&2; exit 1; }
echo "$*" >>"$WORK/journal"
EOF
stub journalctl <<<$'#!/bin/sh\nexit 0'
stub sleep <<<$'#!/bin/sh\necho "sleep $1" >>"$WORK/calls"'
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
# Never the real one: on a host running the input listener it exists.
export LG_BUDDY_STAMP="$WORK/physical-input"

failures=0
start() { name="$1"; echo "$2" >"$WORK/tv"; : >"$WORK/calls"; : >"$WORK/jobs"; : >"$WORK/journal"; rm -f "$LG_BUDDY_STAMP" "$WORK/wakes-to" "$WORK/no-logger" "$WORK/refuse" "$WORK/wol-lost" "$WORK/drop"; }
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
journal() { grep -cE -- "$1" "$WORK/journal"; } # lines matching a pattern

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

start "off by hand" Active
unit="$(grep -oE '[^/]+\.(service|scope)' /proc/self/cgroup | tail -n 1)"
# As in a shell started by a service: the variable is set, but isn't about our output.
JOURNAL_STREAM=1:2 run off
check "the journal has who, from where and the state before" eq "$(grep -cF -- "-t lg-buddy -- lg-buddy: powering TV off \
(command=off, unit=${unit:-none}, user=$(id -un)${SUDO_USER:+ (sudo by $SUDO_USER)}, parent=$(cat /proc/$$/comm), state before=Active)" \
  "$WORK/journal")" 1
check "logged once" eq "$(journal 'powering TV off')" 1
check "the journal has the outcome" eq "$(journal 'power-off sent')" 1
check "the terminal shows it too" has "powering TV off (command=off"

start "off under systemd" Active
: >"$WORK/out"
stream="$(stat -c %d:%i "$WORK/out")"
JOURNAL_STREAM="$stream" "$ROOT/bin/lg-buddy" off >"$WORK/out" 2>&1
out="$(cat "$WORK/out")"
check "logged to stdout" has "powering TV off (command=off"
check "no duplicate through logger" eq "$(journal .)" 0

start "off, logger fails" Active
touch "$WORK/no-logger"
run off
check "off is sent" eq "$(calls power_off)" 1
check "exits 0" eq "$rc" 0
check "no noise from logger" lacks "no socket"

start "off, no answer" unreachable
run off
check "the journal has who and why" eq "$(journal "nothing sent \(command=off,.*\): ConnectionRefusedError: .*3001\)$")" 1
check "no traceback" lacks "Traceback"

start "off, power-off fails with a pairing key in the error" Active
key=0123456789abcdef0123456789abcdef
echo "Boom: $key {'client-key': 'short', 'error': 'x'}" >"$WORK/refuse"
run off
check "the journal has the reason" eq "$(journal 'power-off failed, .*: Boom: ')" 1
check "no pairing key" eq "$(grep -cE "$key|short" <<<"$out")" 0

start "off, skipped" "Active Standby"
run off
check "the journal has who and why" eq "$(journal "TV already off, nothing sent \(command=off,.*'Active Standby'")" 1

for state in "Screen Saver" "Screen Off"; do
  start "off, TV in $state" "$state"
  run off
  check "off is sent" eq "$(calls power_off)" 1
  check "exits 0" eq "$rc" 0
done

for state in "Power Off" Suspend; do
  start "off, TV in $state" "$state"
  run off
  check "off is not sent" eq "$(calls power_off)" 0
done

start "off, skipped for a reboot" Active
echo "1506 reboot.target start waiting" >"$WORK/jobs"
run off
check "the journal has who and why" eq "$(journal 'rebooting.*\(command=off,')" 1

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

start "nightly-clean, TV active" Active
run nightly-clean
check "no wake packet" eq "$(calls wol)" 0
check "the input is left alone" eq "$(calls 'set_input HDMI_2')" 0
check "nothing is powered off" eq "$(calls power_off)" 0
check "exits 0" eq "$rc" 0

start "nightly-clean, TV in standby" "Active Standby"
run nightly-clean
check "one wake packet, then one power-off" eq "$(grep -xE 'wol|power_off' "$WORK/calls" | xargs)" "wol power_off"
check "logs the state before and after" eq "$(grep -cE "TV state (before|after): .*'Active Standby'" <<<"$out")" 2
check "exits 0" eq "$rc" 0

start "nightly-clean, TV showing its screen saver" "Screen Saver"
run nightly-clean
check "powered off without waking it" eq "$(grep -xE 'wol|set_input HDMI_2|power_off' "$WORK/calls" | xargs)" "power_off"
check "the power-off logs the state before" eq "$(journal 'powering TV off \(command=nightly-clean,.*state before=Screen Saver\)')" 1
check "exits 0" eq "$rc" 0

start "nightly-clean, TV wakes into its screen saver" "Active Standby"
echo "Screen Saver" >"$WORK/wakes-to"
run nightly-clean
check "one wake packet, then one power-off" eq "$(grep -xE 'wol|power_off' "$WORK/calls" | xargs)" "wol power_off"
check "exits 0" eq "$rc" 0

for state in "Screen Saver" "Active Standby"; do
  start "nightly-clean, TV in $state, keyboard used 29 minutes ago" "$state"
  touch -d "29 minutes ago" "$LG_BUDDY_STAMP"
  run nightly-clean
  check "the TV is not contacted" eq "$(wc -l <"$WORK/calls")" 0
  check "says why" has "keyboard or mouse used in the last 30 minutes"
  check "exits 0" eq "$rc" 0
done

start "nightly-clean, keyboard used 31 minutes ago" "Screen Saver"
touch -d "31 minutes ago" "$LG_BUDDY_STAMP"
run nightly-clean
check "powered off" eq "$(calls power_off)" 1

start "nightly-clean, TV active, keyboard used hours ago" Active
touch -d "5 hours ago" "$LG_BUDDY_STAMP"
run nightly-clean
check "the TV is left alone" eq "$(calls power_off)" 0

start "nightly-clean, TV gives no answer in standby" silent
run nightly-clean
check "three spaced tries before the wake packet" eq "$(sed '/^wol$/q' "$WORK/calls" | xargs)" \
  "get_power_state sleep 5 get_power_state sleep 5 get_power_state wol"
check "one wake packet, then one power-off" eq "$(grep -xE 'wol|power_off' "$WORK/calls" | xargs)" "wol power_off"
check "logs that there was no answer, and why" has "TV state before: no answer after 3 tries, probably off: ConnectionRefusedError"
check "the power-off names the command" eq "$(journal 'powering TV off \(command=nightly-clean,')" 1
check "exits 0" eq "$rc" 0

start "nightly-clean, TV accepts connections in standby but never answers" hanging
stub timeout <<<$'#!/bin/sh\nshift; exec "$REAL_TIMEOUT" 0.5 "$@"' # don't wait the full time
out="$("$REAL_TIMEOUT" 20 "$ROOT/bin/lg-buddy" nightly-clean 2>&1)"; rc=$?
rm "$WORK/stubs/timeout"
check "one wake packet, then one power-off" eq "$(grep -xE 'wol|power_off' "$WORK/calls" | xargs)" "wol power_off"
check "exits 0" eq "$rc" 0

for drop in 1 2; do
  start "nightly-clean, TV active but the first $drop of 3 tries fail" Active
  echo "$drop" >"$WORK/drop"
  run nightly-clean
  check "the TV is left alone" eq "$(grep -cxE 'wol|power_off|set_input HDMI_2' "$WORK/calls")" 0
  check "exits 0" eq "$rc" 0
done

start "nightly-clean, TV unreachable" unreachable
run nightly-clean
check "exits non-zero" eq "$rc" 1
check "nothing is powered off" eq "$(calls power_off)" 0

start "nightly-clean, TV does not wake" "Active Standby"
touch "$WORK/wol-lost"
run nightly-clean
check "exits non-zero" eq "$rc" 1
check "says why" has "TV did not turn on"
check "nothing is powered off" eq "$(calls power_off)" 0

start "nightly-clean, TV refuses" "Active Standby"
touch "$WORK/refuse"
run nightly-clean
check "power-off was tried once" eq "$(calls power_off)" 1
check "exits non-zero" eq "$rc" 1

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

# The input listener keeps the time of the last physical input here.
export LG_BUDDY_STAMP="$WORK/stamp"

start "unlock with recent physical input" Active
touch "$LG_BUDDY_STAMP"
{ signal true; signal false; } >"$WORK/signals"
listen
check "one on" eq "$(calls on)" 1

start "unlock from a remote session" Active
touch -d '10 minutes ago' "$LG_BUDDY_STAMP"
{ signal true; signal false; } >"$WORK/signals"
listen
check "the TV is left alone" eq "$(calls on)" 0
rm "$LG_BUDDY_STAMP"

# Fake input devices: a sysfs tree plus one FIFO per device to write events to.
SYS="$WORK/sys"; DEV="$WORK/dev"
mkdir -p "$SYS/class/input" "$DEV"
device() { # device <event node> <path below devices/> <bustype> <ev> <key> <rel>
  local dir="$SYS/devices/$2"
  mkdir -p "$dir/$1" "$dir/id" "$dir/capabilities"
  echo "$1" >"$dir/name"; echo "$3" >"$dir/id/bustype"
  echo "$4" >"$dir/capabilities/ev"; echo "$5" >"$dir/capabilities/key"; echo "$6" >"$dir/capabilities/rel"
  ln -s "$dir" "$dir/$1/device"
  ln -s "$dir/$1" "$SYS/class/input/$1"
  mkfifo "$DEV/$1"
}
KEYS="ffffffffffffffff fffffffffffffffe" PAD="7cdb000000000000 0 0 0 0"
device event1 pci0/usb1/input/input1 0003 120013 "$KEYS" 0          # USB keyboard
device event2 pci0/usb2/input/input2 0003 17 "70000 0 0 0 0" 3      # USB mouse
device event3 virtual/input/input3 0003 120013 "$KEYS" 0            # Sunshine keyboard
device event4 virtual/input/input4 0003 17 "70000 0 0 0 0" 3        # Sunshine mouse
device event5 virtual/misc/uhid/a/input/input5 0005 120013 "$KEYS" 0 # Bluetooth keyboard
device event6 virtual/misc/uhid/b/input/input6 0005 20000b "$PAD" 0 # emulated Bluetooth gamepad
device event7 pci0/rc/rc0/input7 001e 100013 "$KEYS" 0              # TV remote over CEC
device event8 pci0/acpi.video_bus.0/input/input8 0019 3 "3f000000000000" 0 # firmware display keys
device event9 platform/PNP0C0C:00/input/input9 0019 3 "10000000000000 0" 0 # power button
device event10 pci0/sound/card1/input10 0000 21 0 0                 # headphone jack
device event11 pci0/usb3/bluetooth/hci0/hci0:1/input11 0005 120013 "$KEYS" 0 # Bluetooth keyboard, kernel hidp
device event12 pci0/i2c-1/input/input12 0018 b "400 0 0 0 0 0" 0    # touchscreen (BTN_TOUCH)

listener() { # listener <IDLE_SECS>
  LG_BUDDY_SYSFS="$SYS/class/input" LG_BUDDY_DEVDIR="$DEV" LG_BUDDY_BIN="$WORK/stubs/fake-lg-buddy" \
    IDLE_SECS="$1" "$ROOT/bin/lg-buddy-input-listen" >"$WORK/listener.log" 2>&1 &
  listener=$!
  until_true "[ -e '$LG_BUDDY_STAMP' ]"
}
stop_listener() { kill "$listener"; wait "$listener" 2>/dev/null; rm -f "$LG_BUDDY_STAMP"; }
until_true() { for _ in $(seq 100); do eval "$1" && return 0; command -p sleep 0.05; done; return 1; }
settle() { command -p sleep 0.4; }
event() { # event <node> <type> <value>; 24-byte struct input_event on 64-bit
  python3 -c 'import struct,sys; sys.stdout.buffer.write(struct.pack("llHHi",0,0,int(sys.argv[1]),30,int(sys.argv[2])))' "$2" "$3" >"$DEV/$1"
}
# Hold every FIFO open, so the listener never sees an end of file.
for n in $(seq 12); do eval "exec {hold$n}<>'$DEV/event$n'"; done

for case in "event1:1:USB keyboard" "event2:2:USB mouse" "event5:1:Bluetooth keyboard" "event9:1:power button" \
  "event11:1:Bluetooth keyboard (kernel hidp)" "event12:1:touchscreen"; do
  IFS=: read -r node kind label <<<"$case"
  start "$label" Active
  listener 60
  check "no wake before any input" eq "$(calls wake)" 0
  check "stamp says nobody is here yet" eq "$(stat -c %Y "$LG_BUDDY_STAMP" 2>/dev/null)" 0
  event "$node" "$kind" 1
  check "wakes" until_true '[ "$(calls wake)" = 1 ]'
  event "$node" "$kind" 1; settle
  check "no second wake while in use" eq "$(calls wake)" 1
  check "stamp is fresh" [ $(($(date +%s) - $(stat -c %Y "$LG_BUDDY_STAMP" 2>/dev/null || echo 0))) -le 5 ]
  stop_listener
done

start "virtual and non-desk devices" Active
listener 60
for node in event3 event4 event6 event7 event8 event10; do event "$node" 1 1; event "$node" 2 1; done
settle
check "no wake" eq "$(calls wake)" 0
check "stamp still says nobody is here" eq "$(stat -c %Y "$LG_BUDDY_STAMP" 2>/dev/null)" 0
event event1 1 1
check "a physical key still wakes after remote input" until_true '[ "$(calls wake)" = 1 ]'
stop_listener

start "idle again" Active
listener "1  # inline comment, as systemd passes it"
event event1 1 1; until_true '[ "$(calls wake)" = 1 ]'
command -p sleep 1.2
event event1 1 1
check "second wake after IDLE_SECS" until_true '[ "$(calls wake)" = 2 ]'
stop_listener

start "wake command hangs" Active
stub hanging-lg-buddy <<<$'#!/bin/sh\necho "$*" >>"$WORK/calls"; exec tail -f /dev/null'
LG_BUDDY_WAKE_TIMEOUT=0.5 LG_BUDDY_SYSFS="$SYS/class/input" LG_BUDDY_DEVDIR="$DEV" \
  LG_BUDDY_BIN="$WORK/stubs/hanging-lg-buddy" IDLE_SECS=1 \
  "$ROOT/bin/lg-buddy-input-listen" >"$WORK/listener.log" 2>&1 &
listener=$!
until_true "[ -e '$LG_BUDDY_STAMP' ]"
event event1 1 1; until_true '[ "$(calls wake)" = 1 ]'
command -p sleep 1.2
event event1 1 1
check "the next wake still runs" until_true '[ "$(calls wake)" = 2 ]'
stop_listener

start "lg-buddy is missing" Active
LG_BUDDY_SYSFS="$SYS/class/input" LG_BUDDY_DEVDIR="$DEV" LG_BUDDY_BIN="$WORK/nope" \
  LG_BUDDY_RESCAN_SECS=0.2 "$ROOT/bin/lg-buddy-input-listen" >"$WORK/listener.log" 2>&1 &
listener=$!
until_true "[ -e '$LG_BUDDY_STAMP' ]"
event event1 1 1
check "the error is logged" until_true "grep -q 'nope wake failed (exit code 127)' '$WORK/listener.log'"
check "the listener keeps running" kill -0 "$listener"
stop_listener

start "keyboard plugged in later" Active
rm "$SYS"/class/input/event{1,2,5,9,11,12}
LG_BUDDY_SYSFS="$SYS/class/input" LG_BUDDY_DEVDIR="$DEV" LG_BUDDY_BIN="$WORK/stubs/fake-lg-buddy" \
  LG_BUDDY_RESCAN_SECS=0.2 "$ROOT/bin/lg-buddy-input-listen" >"$WORK/listener.log" 2>&1 &
listener=$!
settle
check "no stamp without a physical device" [ ! -e "$LG_BUDDY_STAMP" ]
ln -s "$SYS/devices/pci0/usb1/input/input1/event1" "$SYS/class/input/event1"
event event1 1 1
check "wakes" until_true '[ "$(calls wake)" = 1 ]'
stop_listener

start "device unplugged right after a key press" Active
check "the press still counts" python3 - "$ROOT/bin/lg-buddy-input-listen" <<'PY'
import os, runpy, struct, sys
active = runpy.run_path(sys.argv[1])["active"]
r, w = os.pipe()
os.write(w, struct.pack("llHHi", 0, 0, 1, 30, 1))
os.close(w)  # end of file: the device is gone
assert active(r) == (True, True)
PY

name="lg-buddy.service"; : >"$WORK/calls"; out=""
# shellcheck source=lg-buddy.env.example
db_dir="$(. "$HERE/lg-buddy.env.example" && dirname "$PAIRING_DB")"
check "stops before the example PAIRING_DB is unmounted" \
  grep -qxE "(Wants|Requires)MountsFor=$db_dir" "$ROOT/systemd/lg-buddy.service"

name="lg-buddy-nightly.timer"
check "runs every night at 03:00" grep -qx 'OnCalendar=\*-\*-\* 03:00:00' "$ROOT/systemd/lg-buddy-nightly.timer"
# A missed run would otherwise start at the next boot and turn the TV off.
check "does not catch up on missed runs" eq "$(grep -ci '^[[:space:]]*Persistent' "$ROOT/systemd/lg-buddy-nightly.timer")" 0

echo
if [ "$failures" -gt 0 ]; then echo "$failures check(s) failed"; exit 1; fi
echo "all checks passed"
