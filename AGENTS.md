# lg-buddy

@CONTRIBUTING.md

Keep an LG WebOS TV in sync with a Linux host's power and session state. Bash CLI + systemd units — no compiled artifacts.

## Overview

Three scripts in `bin/`:

- **`lg-buddy`** — the single entry point called by every trigger. Talks to the TV over the WebOS WebSocket API via `bscpylgtv`; sends Wake-on-LAN packets for cold-start. Five subcommands: `on`, `wake`, `off`, `sync-input`, `status`.
- **`lg-buddy-unlock-listen`** — a long-running daemon (user systemd service) that monitors the freedesktop `ScreenSaver.ActiveChanged` D-Bus signal and calls `lg-buddy on` on unlock. Covers the idle-lock / unlock path, which is not a power event and therefore not handled by the sleep/resume hooks.
- **`lg-buddy-input-listen`** — a long-running user service wrapping `swayidle`; calls `lg-buddy wake` on the first input after `IDLE_SECS` idle, including on the lock screen.

## Commands

```bash
lg-buddy on          # wake the TV (WOL + wait + set_input); idempotent if already on
lg-buddy wake        # same, but do nothing if the TV is already on
lg-buddy off         # power off; skip if host is rebooting; exit 1 if the TV is unreachable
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
| `lg-buddy-unlock.service` (user) | session unlock (D-Bus signal) | `lg-buddy on` |
| `lg-buddy-input.service` (user) | first input after `IDLE_SECS` idle (`swayidle`) | `lg-buddy wake` |

The `on` path: if TV is already active, re-select input only. If off, spray `WOL_COUNT` WOL packets (2 s apart), wait 6 s for the panel to boot, then retry `set_input` up to `INPUT_RETRIES` times (re-sending WOL on each retry). The `off` path is a no-op if `systemctl list-jobs` shows a queued start job for `reboot.target`, `kexec.target` or `soft-reboot.target`.

## Conventions and Gotchas

- **WebOS 1008 throttle**: rapid successive `bscpylgtv` connections trip WebOS error `1008 EWS Try Again Later`, which does **not** self-clear. Space out calls; avoid any retry loop that reconnects without adequate backoff. This is why `cmd_on` sleeps between WOL packets and before the first `set_input` attempt, and why `on`, `wake` and `off` take a shared lock.
- **Pairing DB**: keep `PAIRING_DB` on a partition that survives an OS-drive wipe (e.g. `/mnt/nvme1/lg-buddy/pairing.db`). If the file is lost, the TV will re-prompt for pairing on the next connect.
- **Unmount order**: `off` at shutdown needs `PAIRING_DB`, so `lg-buddy.service` must stop before that drive is unmounted. `WantsMountsFor=` in the unit covers the `lg-buddy.env.example` path. `After=local-fs.target` would not: `nofail` mounts are not ordered before it.
- **Unreachable is not off**: the TV keeps answering on the network while it is off. No answer means its state is unknown, so `off` fails instead of reporting success.
- **Two unlock signals**: KDE emits `ActiveChanged` on two object paths, so the unlock listener acts only on a state change.
- **Session unlock vs power events**: idle screen-lock and unlock are NOT power/resume events — `lg-buddy-wake.service` and the sleep hook never fire for them. `lg-buddy-unlock-listen` exists specifically to cover this gap via D-Bus `ScreenSaver.ActiveChanged`.
- **Unlock is too late for a dark TV**: `ActiveChanged` fires only after the password is entered. `lg-buddy-input-listen` wakes the TV on the keypress before that. Don't rely on the TV waking itself when the video signal returns; that stopped working on desktop-1.
- **Config is gitignored**: `*.env` is in `.gitignore` (with `!*.env.example` exception). Never commit actual credentials or IP/MAC addresses.
- **No build step**: pure Bash, no compilation. `tests/run.sh` runs the scripts offline against a fake TV command and runs on every PR (`test.yml`).
