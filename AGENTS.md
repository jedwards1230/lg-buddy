# lg-buddy

@CONTRIBUTING.md

Keep an LG WebOS TV in sync with a Linux host's power and session state. Bash CLI + systemd units — no compiled artifacts.

## Overview

Three scripts in `bin/`:

- **`lg-buddy`** — the single entry point called by every trigger. Talks to the TV over the WebOS WebSocket API via `bscpylgtv`; sends Wake-on-LAN packets for cold-start. Six subcommands: `on`, `wake`, `off`, `nightly-clean`, `sync-input`, `status`.
- **`lg-buddy-unlock-listen`** — a long-running daemon (user systemd service) that monitors the freedesktop `ScreenSaver.ActiveChanged` D-Bus signal and calls `lg-buddy on` on unlock, unless the unlock came from a remote session. Covers the idle-lock / unlock path, which is not a power event and therefore not handled by the sleep/resume hooks.
- **`lg-buddy-input-listen`** — a long-running system service (Python, standard library only) that reads the physical input devices; calls `lg-buddy wake` on the first keypress or mouse move after `IDLE_SECS` idle, including on the lock and login screens. `--list` shows which devices count as physical.

## Commands

```bash
lg-buddy on          # wake the TV (WOL + wait + set_input); idempotent if already on
lg-buddy wake        # same, but do nothing if the TV is already on
lg-buddy off         # power off; skip if host is rebooting; exit 1 if the TV is unreachable
lg-buddy nightly-clean  # power off a TV nobody is using (woken first if off); no-op if it shows a picture
lg-buddy sync-input  # set input only if TV is already on
lg-buddy status      # print power state; exit 1 if TV is unreachable
```

Config is read from `/etc/lg-buddy/lg-buddy.env` (override with `LG_BUDDY_ENV=`). See `lg-buddy.env.example` for all knobs (`TV_IP`, `TV_MAC`, `TV_INPUT`, `PAIRING_DB`, `BSCPYLGTV`, `WOL_COUNT`, `INPUT_RETRIES`, `IDLE_SECS`).

## Install

### Ansible (preferred for homelab)

Deployed by the `desktop-common` Ansible role in `repos/homelab-ansible`, gated on `desktop_install_lg_buddy: true` in host vars.

### Manual / tarball

Steps are in the [README](README.md#install).

## Architecture

| Component | Trigger | Action |
|---|---|---|
| `lg-buddy.service` (system) | boot / shutdown | `lg-buddy on` / `lg-buddy off` |
| `lg-buddy-wake.service` (system) | resume from any sleep state | `lg-buddy on` |
| `systemd/system-sleep/lg-buddy` (sleep hook) | pre-suspend/hibernate | `lg-buddy off` |
| `lg-buddy-unlock.service` (user) | session unlock (D-Bus signal) with physical input in the last minute | `lg-buddy on` |
| `lg-buddy-input.service` (system) | first physical input after `IDLE_SECS` idle | `lg-buddy wake` |
| `lg-buddy-nightly.timer` → `lg-buddy-nightly.service` (system, optional: only for an OLED TV on a host that stays on overnight) | every night at 03:00 | `lg-buddy nightly-clean` |

The `on` path: if TV is already active, re-select input only. If off, spray `WOL_COUNT` WOL packets (2 s apart), wait 6 s for the panel to boot, then retry `set_input` up to `INPUT_RETRIES` times (re-sending WOL on each retry). The `off` path is a no-op if `systemctl list-jobs` shows a queued start job for `reboot.target`, `kexec.target` or `soft-reboot.target`.

## Conventions and Gotchas

- **WebOS 1008 throttle**: rapid successive `bscpylgtv` connections trip WebOS error `1008 EWS Try Again Later`, which does **not** self-clear. Space out calls; avoid any retry loop that reconnects without adequate backoff. This is why `cmd_on` sleeps between WOL packets and before the first `set_input` attempt, and why `on`, `wake`, `off` and `nightly-clean` take a shared lock.
- **Pairing DB**: keep `PAIRING_DB` on a partition that survives an OS-drive wipe (e.g. `/mnt/nvme1/lg-buddy/pairing.db`). If the file is lost, the TV will re-prompt for pairing on the next connect.
- **Unmount order**: `off` at shutdown needs `PAIRING_DB`, so `lg-buddy.service` must stop before that drive is unmounted. `WantsMountsFor=` in the unit covers the `lg-buddy.env.example` path. `After=local-fs.target` would not: `nofail` mounts are not ordered before it.
- **Unreachable is not off**: the TV keeps answering on the network while it is off. No answer means its state is unknown, so `off` fails instead of reporting success. `nightly-clean` is the exception: it treats a TV that stays silent for three spaced tries as off, because it is unproven that every TV still answers after hours in standby, and the job would otherwise do nothing.
- **Standby is not a power-off**: a TV that loses its signal goes to standby or to its screen saver by itself, and `bscpylgtv`'s `power_off` returns without sending anything unless the TV is on. `nightly-clean` therefore wakes a TV in standby first. That this makes an OLED panel run its cleaning is unconfirmed.
- **`Screen Saver` is on**: a C2 with no signal sat in `Screen Saver` all night, and stayed there after a wake. `is_on` follows `bscpylgtv`'s own list of off states. `is_active` (showing a picture) is only for deciding whether the TV may be in use or needs waking.
- **`nightly-clean` must not turn off a TV in use**: it leaves the TV alone if there was physical input in the last 30 minutes or any of the first tries reports `Active`, sends no power-off unless the TV reports that it is on after the wake, and the timer has no `Persistent=true`, which would run a missed job at boot. `OnCalendar` still fires on resume if the time passed during sleep, so the timer is only for hosts that stay on overnight.
- **`nightly-clean` must finish within 60 s**: it holds the lock, and `wake` stops waiting for it after 60 s. Keep the sleeps short and the state queries capped: `bscpylgtv` retries a silent TV for about 20 s per call.
- **Every power-off decision must be in the journal**, with who asked (`asked_by`) and the state before, so an unexpected power-off can be traced. `log` also calls `logger` unless stdout already is the journal. Log process names only, never arguments, and pass `bscpylgtv` errors through `reason`, which removes pairing keys. `tests/run.sh` must stub `logger`, or test runs leave fake power-offs in the real journal.
- **Two unlock signals**: KDE emits `ActiveChanged` on two object paths, so the unlock listener acts only on a state change.
- **Only someone at the desk wakes the TV**: Sunshine creates its keyboard and mouse under `/sys/devices/virtual/`, and remote desktop input never reaches `/dev/input`, so neither counts. Don't go back to `swayidle` for this: the compositor reports remote and physical input alike. Bluetooth keyboards and mice are the exception that also lives under `virtual` (BlueZ uses `uhid`). A key remapper that grabs the real device (`keyd`, `kmonad`) would hide it from the listener.
- **`/run/lg-buddy/physical-input`**: its mtime is the last physical input. If it is missing, the unlock listener can't tell and wakes the TV. `nightly-clean` goes by the TV's state alone, or it would never run on a host without the input listener.
- **Boot and resume always run `on`**, including Wake-on-LAN wakes. No signal has been shown to tell a LAN wake from the power button on desktop-1. Its SMBIOS wake-up type reads `Power Switch` even after a software reboot.
- **Session unlock vs power events**: idle screen-lock and unlock are NOT power/resume events — `lg-buddy-wake.service` and the sleep hook never fire for them. `lg-buddy-unlock-listen` exists specifically to cover this gap via D-Bus `ScreenSaver.ActiveChanged`.
- **Unlock is too late for a dark TV**: `ActiveChanged` fires only after the password is entered. `lg-buddy-input-listen` wakes the TV on the keypress before that. Don't rely on the TV waking itself when the video signal returns; that stopped working on desktop-1.
- **Config is gitignored**: `*.env` is in `.gitignore` (with `!*.env.example` exception). Never commit actual credentials or IP/MAC addresses.
- **No build step**: Bash and one Python script, no compilation. `tests/run.sh` runs the scripts offline against a fake TV command and runs on every PR (`test.yml`).
