# docker-desktop-rdp

Run **Docker Desktop for Linux inside WSL Ubuntu** and use it from the GNOME desktop you reach over RDP (the Windows Terminal "enhanced session" desktop).

Docker Desktop on Windows can't put its window inside a Linux RDP desktop. This script installs the **Linux** build of Docker Desktop inside WSL, using nested KVM, and works around the problems that stop it showing up in the RDP session.

> ⚠️ Docker doesn't support this setup. It works on the setup listed below, but a future Docker Desktop update could break it.

## Tested on

- Windows 11 with WSL 2 and nested virtualization (`/dev/kvm` present inside WSL)
- Ubuntu 26.04 with systemd enabled
- GNOME desktop over RDP (Windows Terminal enhanced session)
- Docker Desktop 4.100.1

## Requirements

- WSL 2 distro with **systemd** enabled (`ps -p 1 -o comm=` prints `systemd`)
- **`/dev/kvm`** available inside WSL
- x86_64 (amd64)
- `sudo` access

## Quick start

Run it straight from GitHub in your WSL Ubuntu terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/adinmaccabee/docker-desktop-rdp/main/docker-desktop-rdp.sh | bash
```

Or from Windows PowerShell:

```powershell
wsl -d Ubuntu -- bash -c "curl -fsSL https://raw.githubusercontent.com/adinmaccabee/docker-desktop-rdp/main/docker-desktop-rdp.sh | bash"
```

To run a single command, add `-s -- <command>`:

```bash
curl -fsSL https://raw.githubusercontent.com/adinmaccabee/docker-desktop-rdp/main/docker-desktop-rdp.sh | bash -s -- restart
```

You can also clone the repo and run `./docker-desktop-rdp.sh` instead.

If the script says it added you to the `kvm` group:

1. Run `wsl --shutdown` in Windows.
2. Reconnect to the RDP desktop.
3. Run the script again with `desktop`, then with `restart`:
   ```bash
   curl -fsSL https://raw.githubusercontent.com/adinmaccabee/docker-desktop-rdp/main/docker-desktop-rdp.sh | bash -s -- desktop
   curl -fsSL https://raw.githubusercontent.com/adinmaccabee/docker-desktop-rdp/main/docker-desktop-rdp.sh | bash -s -- restart
   ```

Then open **Docker Desktop** from the GNOME app grid.

## Commands

| Command | What it does |
|---|---|
| `all` (default) | `install` + `desktop` + `restart` |
| `install` | Adds Docker's apt repo, installs the Docker Desktop `.deb`, adds you to `kvm` (uses sudo) |
| `desktop` | Installs the app-grid launcher, icon, login autostart, systemd drop-in and `docker-desktop-rdp.path` (no sudo) |
| `open` | Shows the Docker Desktop window, or starts Docker Desktop if it isn't running |
| `restart` | Fully restarts Docker Desktop using the live RDP session's display |
| `stop` | Quits Docker Desktop |
| `status` | Shows the service, engine version and running containers |
| `test` | Runs a dice-roller page on <http://localhost:8080> to check things work |
| `test-rm` | Removes the test container |

`open` and `restart` work from any WSL terminal. They read the display settings from the running RDP desktop.

## Why the extra plumbing is needed

| Problem | Cause | Fix |
|---|---|---|
| Apt fails with `Malformed entry … (Component)` | Some Ubuntu releases leave the codename empty in `/etc/os-release` | Codename falls back to `lsb_release`, then to `noble` |
| Window crashes on start | `docker-desktop.service` runs under the systemd user manager, which doesn't know the RDP desktop's Wayland/X display | The desktop's display settings are written to `~/.config/docker-desktop-rdp.env` and loaded by a systemd drop-in (`EnvironmentFile=`) |
| No icon in the app grid | The RDP desktop runs in its own mount namespace and can't see `/usr/share/applications` or `/opt/docker-desktop`. Only `$HOME` and `/tmp` are shared | The launcher and icon are copied into `~/.local/share` |
| No tray (whale) icon | The desktop uses a private D-Bus, not the systemd user bus | The desktop's `DBUS_SESSION_BUS_ADDRESS` is passed to the service |
| Clicking the icon (or autostart) does nothing | The RDP desktop can't see `/run/user/<uid>`, so it can't reach the systemd user manager to start Docker Desktop | The launcher only saves the desktop's display settings and writes a request file in `~/.config`. A `docker-desktop-rdp.path` unit, running outside the desktop, sees it and starts or shows Docker Desktop |
| After closing the window, it never comes back | Docker Desktop can't open a new window once its first one is closed (the tray, the icon and a second launch all fail), and its UI can't be restarted on its own | Clicking the icon while the window is closed restarts Docker Desktop (about 30 seconds; containers stop and come back if they have a restart policy). While the window is open, clicking the icon just brings it to the front |
| After `wsl --shutdown` or a WSL checkpoint, the window never appears ("Docker Desktop couldn't open a window") | WSL kills Docker Desktop mid-run and leaves the UI's GPU/shader caches corrupt | Every full start (`restart`, or the launcher after a new login) stops Docker Desktop and clears those caches first. They rebuild automatically |

## Files it creates

```
~/.local/bin/start-docker-desktop-rdp.sh                          launcher (app grid + autostart), runs in the desktop
~/.local/bin/docker-desktop-rdp-handler.sh                        opens/starts Docker Desktop, runs outside the desktop
~/.config/systemd/user/docker-desktop-rdp.path                    watches for launcher requests
~/.config/systemd/user/docker-desktop-rdp.service                 runs the handler
~/.local/share/applications/docker-desktop.desktop                app-grid entry
~/.local/share/icons/hicolor/256x256/apps/docker-desktop.png      icon
~/.config/windows-terminal-desktop/autostart/docker-desktop-rdp.desktop
~/.config/autostart/docker-desktop-rdp.desktop
~/.config/systemd/user/docker-desktop.service.d/rdp-session.conf  EnvironmentFile drop-in
~/.config/docker-desktop-rdp.env                                  current desktop's display env (generated)
~/.config/docker-desktop-rdp.env.active                           display env Docker Desktop was last started with (generated)
~/.config/docker-desktop-rdp.request                              launcher request (generated)
```

## Troubleshooting

- **Engine won't start:** check that `/dev/kvm` exists and that `id` lists `kvm`, then run `journalctl --user -u docker-desktop -n 50`.
- **Window doesn't appear, or "Docker Desktop couldn't open a window":** run `./docker-desktop-rdp.sh restart` from a WSL terminal while connected to the RDP desktop. It clears Docker Desktop's GPU caches, which go bad when WSL shuts down while Docker Desktop is running. If you installed with an older version of this script, run `desktop` once to update the launcher and add the `docker-desktop-rdp.path` unit.
- **Clicking the icon does nothing:** check `systemctl --user status docker-desktop-rdp.path` is active, and see what the handler did with `journalctl --user -u docker-desktop-rdp -n 20`.
- **Docker Desktop uses too much memory:** its VM defaults to about 4 GB of RAM and all CPUs. Change this in Docker Desktop under **Settings → Resources**.

## Uninstall

```bash
systemctl --user disable --now docker-desktop docker-desktop-rdp.path
sudo apt-get remove docker-desktop
rm -f ~/.local/bin/start-docker-desktop-rdp.sh \
      ~/.local/bin/docker-desktop-rdp-handler.sh \
      ~/.config/systemd/user/docker-desktop-rdp.path \
      ~/.config/systemd/user/docker-desktop-rdp.service \
      ~/.config/docker-desktop-rdp.env.active \
      ~/.config/docker-desktop-rdp.request \
      ~/.local/share/applications/docker-desktop.desktop \
      ~/.local/share/icons/hicolor/256x256/apps/docker-desktop.png \
      ~/.config/windows-terminal-desktop/autostart/docker-desktop-rdp.desktop \
      ~/.config/autostart/docker-desktop-rdp.desktop \
      ~/.config/docker-desktop-rdp.env
rm -rf ~/.config/systemd/user/docker-desktop.service.d
```
