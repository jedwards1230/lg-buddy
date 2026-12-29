# lg-buddy

Keep an LG WebOS TV in sync with a Linux host's power and session state.
Built for a desktop whose only display is the TV: wake + select the input
when the host comes up, power off when it goes down — and, crucially, wake
the TV again when you unlock an already-running session (an idle screen lock
is not a power event, so nothing else covers that).

Control is over the WebOS WebSocket API via
[`bscpylgtv`](https://github.com/chros73/bscpylgtv), with Wake-on-LAN for the
cold-start path.

## One command, many triggers

Everything routes through a single config-driven script:

```
lg-buddy on          wake the TV, or just set the input if it's already on
lg-buddy wake        wake the TV only if it's off
lg-buddy off         power off (skipped automatically when the host reboots)
lg-buddy nightly-clean  give a TV nobody is using one real power-off (see below)
lg-buddy sync-input   switch input only, if the TV is already on
lg-buddy status      print the TV power state
```

| Trigger | Calls |
|---|---|
| `lg-buddy.service` (boot / shutdown) | `on` / `off` |
| `lg-buddy-wake.service` (resume from any sleep state) | `on` |
| `system-sleep/lg-buddy` (pre-suspend/hibernate) | `off` |
| `lg-buddy-unlock.service` (user session, on unlock at the desk) | `on` |
| `lg-buddy-input.service` (first physical keypress or mouse move after `IDLE_SECS` idle) | `wake` |
| `lg-buddy-nightly.timer` (optional, every night at 03:00; see [Nightly power-off](#nightly-power-off)) | `nightly-clean` |

`on` is idempotent: if the TV is already on it only re-selects the input;
if it's off it sends `WOL_COUNT` wake packets, waits for the panel to boot,
then retries `set_input` up to `INPUT_RETRIES` times (re-sending WOL each
time in case a packet was dropped mid-boot). `off` leaves the TV on if the host
is rebooting (including kexec and soft-reboot), and exits non-zero if the TV
can't be reached, since its state is then unknown.

`lg-buddy-input.service` reads the physical keyboards and mice directly, so it
works on the lock and login screens, where the unlock hook can't help: you
can't type a password into a screen you can't see.

Remote use of a running host leaves the TV alone. Input from Sunshine or a
remote desktop doesn't count, and neither does unlocking from one. Unlocking with
only a fingerprint looks the same as a remote unlock, so press a key as well. Run
`lg-buddy-input-listen --list` to see which devices count as physical. Booting
or resuming the host always turns the TV on, even when Wake-on-LAN did it.

### Nightly power-off

This is optional and off unless you enable `lg-buddy-nightly.timer`. It is for an
OLED TV on a host that stays on overnight. For any other setup, skip it.

OLED TVs run an automatic compensation cycle ("pixel cleaning") after they are
turned off. On a host that never sleeps, the screen only blanks when it locks:
the TV loses its signal and either drops into standby on its own or shows its
screen saver, and is never told to power off. `nightly-clean` gives it one real
power-off a night. A TV in standby has to be woken first, so its screen lights up
briefly. One showing its screen saver is powered off directly.

This only triggers a power-off. Whether that makes the panel run its cleaning is
unconfirmed.

A TV that is showing a picture may be in use, so it is left alone. So is any TV if
the keyboard or mouse was used in the last 30 minutes, which needs
`lg-buddy-input.service`. A game controller doesn't count. A TV that doesn't
answer is asked three times, 5 s apart, and then treated as off, since a TV may
stop answering in standby. The command exits non-zero if the TV doesn't wake or
refuses the power-off, and logs the power state before and after.

Don't enable the timer on a host that sleeps at night: a run missed while the host
was off is skipped, but one missed while it was asleep starts on resume and can
turn the TV off for a moment.

## Why did the TV turn off?

Everything `lg-buddy` does is in the system journal, including runs by hand from
a terminal, script or agent:

```bash
sudo journalctl --since "1 hour ago" -g 'lg-buddy: '
```

Every power-off is logged just before it is sent, with who asked for it and what
the TV reported:

```
lg-buddy: powering TV off (command=off, unit=lg-buddy.service, user=root, parent=systemd, state before=Active)
lg-buddy: power-off sent
```

- `command` is `off` or `nightly-clean`.
- `unit` is the systemd unit it ran in: `lg-buddy.service` at shutdown,
  `lg-buddy-nightly.service` for the timer, `systemd-suspend.service` or similar
  before sleep. A run by hand shows the terminal's or login session's unit, or
  that of the service that started the shell.
- `user` and `parent` are the account and the name of the process that ran it.

A failed or skipped power-off is logged with the reason. The command searches the
message text because the name in front of it differs: it is `lg-buddy` for its own
units and runs by hand, but the listener's name for the `on` and `wake` runs a
listener starts, and `systemd-sleep` for the sleep hook.

No `powering TV off` line at that time means `lg-buddy` didn't do it. Look at the
remote, another app or home automation that controls the TV, the TV's own timers,
or the host blanking the screen, which can make the TV drop into standby by itself.

## Install

Each tagged release ships `lg-buddy-<version>.tar.gz` and a `.sha256` checksum.
The tarball holds `bin/`, `systemd/`, `lg-buddy.env.example` and this README.
In the homelab, the `desktop-common` Ansible role does the same install
(gated by `desktop_install_lg_buddy`).

```bash
# 1. Fetch, verify and unpack (set the release version)
version=X.Y.Z
curl -fsSL -O "https://github.com/jedwards1230/lg-buddy/releases/download/v$version/lg-buddy-$version.tar.gz"
curl -fsSL -O "https://github.com/jedwards1230/lg-buddy/releases/download/v$version/lg-buddy-$version.tar.gz.sha256"
sha256sum -c "lg-buddy-$version.tar.gz.sha256"
tar -xzf "lg-buddy-$version.tar.gz"
cd "lg-buddy-$version"

# 2. Install the scripts, the bscpylgtv venv and the config
sudo mkdir -p /opt/lg-buddy/bin /etc/lg-buddy
sudo install -m755 bin/* /opt/lg-buddy/bin/
sudo python3 -m venv /opt/lg-buddy/venv
sudo /opt/lg-buddy/venv/bin/pip install bscpylgtv
sudo cp lg-buddy.env.example /etc/lg-buddy/lg-buddy.env

# 3. Install the system units, the sleep hook and the user units
sudo cp systemd/*.service systemd/*.timer /etc/systemd/system/
sudo install -Dm755 systemd/system-sleep/lg-buddy /usr/lib/systemd/system-sleep/lg-buddy
mkdir -p ~/.config/systemd/user
cp systemd/user/*.service ~/.config/systemd/user/
```

Edit `/etc/lg-buddy/lg-buddy.env` (see [Config](#config)). If `PAIRING_DB` is on
a separate mount other than `/mnt/nvme1`, run `sudo systemctl edit
lg-buddy.service` and add its directory, so the TV is turned off before the
drive is unmounted:

```ini
[Unit]
WantsMountsFor=/path/to/pairing-db-directory
```

Then enable everything, from inside the graphical session. This turns the TV on:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now lg-buddy.service lg-buddy-input.service
sudo systemctl enable lg-buddy-wake.service
sudo systemctl enable --now lg-buddy-nightly.timer   # optional, see Nightly power-off
systemctl --user daemon-reload
systemctl --user enable --now lg-buddy-unlock.service
```

Upgrading from v0.3.0 or older: the input listener used to be a user unit. Remove it:

```bash
systemctl --user disable --now lg-buddy-input.service
rm ~/.config/systemd/user/lg-buddy-input.service
systemctl --user daemon-reload
```

## Config

| Var | Purpose |
|---|---|
| `TV_IP` / `TV_MAC` | TV address + MAC for WOL |
| `TV_INPUT` | input to select after wake (e.g. `HDMI_2`) |
| `PAIRING_DB` | WebOS pairing token DB (keep on a wipe-surviving partition) |
| `BSCPYLGTV` | path to the `bscpylgtv` CLI |
| `WOL_COUNT` / `INPUT_RETRIES` | cold-start tuning |
| `IDLE_SECS` | seconds without physical input before the next keypress or mouse move checks the TV (default 60) |

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for prerequisites, the lint/smoke-test workflow, and the PR & release process.
