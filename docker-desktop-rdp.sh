#!/usr/bin/env bash
# docker-desktop-rdp.sh
# Install and run Docker Desktop for Linux inside WSL Ubuntu so it shows up in the
# Windows Terminal "enhanced session" GNOME RDP desktop.
#
# Why the extra plumbing is needed:
#   * The RDP desktop runs in its own mount namespace: it can't see /usr/share/applications
#     or /opt/docker-desktop, only $HOME and /tmp are shared. So the launcher + icon live in $HOME.
#   * The desktop has its own Wayland/X display and private D-Bus, separate from the systemd
#     user manager that runs docker-desktop.service. Without them the UI crashes and there's
#     no tray icon, so we pass them to the service via an EnvironmentFile drop-in.
#
# Usage:
#   ./docker-desktop-rdp.sh             same as "all"
#   ./docker-desktop-rdp.sh all         install + desktop + restart
#   ./docker-desktop-rdp.sh install     apt repo, Docker Desktop .deb, kvm group   (sudo)
#   ./docker-desktop-rdp.sh desktop     launcher, icon, autostart, systemd drop-in (no sudo)
#   ./docker-desktop-rdp.sh open        show the Docker Desktop window (start it if needed)
#   ./docker-desktop-rdp.sh restart     full restart using the live RDP session's display
#   ./docker-desktop-rdp.sh stop        quit Docker Desktop
#   ./docker-desktop-rdp.sh status      service / engine / containers
#   ./docker-desktop-rdp.sh test        run a dice-roller page on http://localhost:8080
#   ./docker-desktop-rdp.sh test-rm     remove the test container
set -euo pipefail

UIDN=$(id -u)
SESSION_RUNTIME="/tmp/.wt-enhanced-session-$UIDN"
ENV_FILE="$HOME/.config/docker-desktop-rdp.env"
ACTIVE_ENV="$HOME/.config/docker-desktop-rdp.env.active"
REQUEST_FILE="$HOME/.config/docker-desktop-rdp.request"
LAUNCHER="$HOME/.local/bin/start-docker-desktop-rdp.sh"
HANDLER="$HOME/.local/bin/docker-desktop-rdp-handler.sh"
UNIT_DIR="$HOME/.config/systemd/user"
ICON="$HOME/.local/share/icons/hicolor/256x256/apps/docker-desktop.png"
APP_FILE="$HOME/.local/share/applications/docker-desktop.desktop"
DROPIN="$HOME/.config/systemd/user/docker-desktop.service.d/rdp-session.conf"
AUTOSTART_DIRS=("$HOME/.config/windows-terminal-desktop/autostart" "$HOME/.config/autostart")
TEST_DIR="$HOME/docker-test"

usage() {
  cat <<'EOF'
docker-desktop-rdp.sh - Docker Desktop for Linux inside WSL, usable from the GNOME RDP desktop

Usage: docker-desktop-rdp.sh [command]
   or: curl -fsSL https://raw.githubusercontent.com/adinmaccabee/docker-desktop-rdp/main/docker-desktop-rdp.sh | bash -s -- [command]

  all        install + desktop + restart (default)
  install    apt repo, Docker Desktop .deb, kvm group   (sudo)
  desktop    launcher, icon, autostart, systemd drop-in (no sudo)
  open       show the Docker Desktop window (start it if needed)
  restart    full restart using the live RDP session's display
  stop       quit Docker Desktop
  status     service / engine / containers
  test       run a dice-roller page on http://localhost:8080
  test-rm    remove the test container
EOF
}

say() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }

# Talk to the systemd user manager, not the desktop's private bus.
user_systemctl() {
  XDG_RUNTIME_DIR="/run/user/$UIDN" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$UIDN/bus" \
    systemctl --user "$@"
}

# ---------------------------------------------------------------- install (sudo)
do_install() {
  say "Adding Docker apt repo"
  sudo rm -f /etc/apt/sources.list.d/docker.list
  sudo apt-get update
  sudo apt-get install -y ca-certificates curl gnupg pass gnome-terminal
  sudo install -m 0755 -d /etc/apt/keyrings
  sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  sudo chmod a+r /etc/apt/keyrings/docker.asc

  local codename
  codename=$(. /etc/os-release && echo "${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}")
  [ -n "$codename" ] || codename=$(lsb_release -cs 2>/dev/null || true)
  [ -n "$codename" ] || codename=noble
  curl -fsI "https://download.docker.com/linux/ubuntu/dists/$codename/Release" >/dev/null || codename=noble
  say "Using Docker repo for: $codename"
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $codename stable" \
    | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
  sudo apt-get update

  say "Downloading Docker Desktop"
  local tmp; tmp=$(mktemp -d); chmod 755 "$tmp"
  curl -fL -o "$tmp/docker-desktop-amd64.deb" "https://desktop.docker.com/linux/main/amd64/docker-desktop-amd64.deb"
  chmod 644 "$tmp/docker-desktop-amd64.deb"
  sudo apt-get install -y "$tmp/docker-desktop-amd64.deb"
  rm -rf "$tmp"

  say "Granting KVM access"
  [ -e /dev/kvm ] || warn "/dev/kvm not found - enable nested virtualization for WSL or Docker Desktop won't start"
  if ! id -nG | tr ' ' '\n' | grep -qx kvm; then
    sudo usermod -aG kvm "$USER"
    warn "Added you to the kvm group. Run 'wsl --shutdown' in Windows, reconnect to the RDP desktop, then run this script again with: desktop, then restart"
  fi
}

# ---------------------------------------------------------------- desktop (no sudo)
write_launcher() {
  mkdir -p "$(dirname "$LAUNCHER")"
  cat > "$LAUNCHER" <<'LAUNCH'
#!/usr/bin/env bash
# Opens Docker Desktop from the RDP desktop (app grid icon + autostart).
# Saves this session's display/D-Bus env and asks docker-desktop-rdp.path to open it.
SESSION_RUNTIME="${XDG_RUNTIME_DIR:-/tmp/.wt-enhanced-session-$(id -u)}"
WL="${WAYLAND_DISPLAY:-wayland-0}"
case "$WL" in /*) ;; *) WL="$SESSION_RUNTIME/$WL" ;; esac
D="${DISPLAY:-:0}"
XA="${XAUTHORITY:-$(ls "$SESSION_RUNTIME"/.mutter-Xwaylandauth.* 2>/dev/null | head -1)}"
CD="${XDG_CURRENT_DESKTOP:-ubuntu:GNOME}"
ST="${XDG_SESSION_TYPE:-wayland}"
SESSION_BUS="${DBUS_SESSION_BUS_ADDRESS:-}"

ENV_FILE="$HOME/.config/docker-desktop-rdp.env"
mkdir -p "$(dirname "$ENV_FILE")"
# Write atomically: the handler may read it the moment the request lands.
printf '%s\n' "DISPLAY=$D" "XAUTHORITY=$XA" "WAYLAND_DISPLAY=$WL" \
  "XDG_CURRENT_DESKTOP=$CD" "XDG_SESSION_TYPE=$ST" \
  "DBUS_SESSION_BUS_ADDRESS=$SESSION_BUS" > "$ENV_FILE.tmp"
mv -f "$ENV_FILE.tmp" "$ENV_FILE"

# The RDP desktop can't reach the systemd user manager (/run/user is hidden from it), so
# just drop a request; docker-desktop-rdp.path (outside the desktop) does the rest.
date +%s%N > "$HOME/.config/docker-desktop-rdp.request"
LAUNCH
  chmod +x "$LAUNCHER"

  cat > "$HANDLER" <<'HANDLE'
#!/usr/bin/env bash
# Run by docker-desktop-rdp.service (under the systemd user manager, outside the RDP
# desktop) whenever the desktop's launcher drops a request.
#   - Window open (running for this desktop session): bring it to the front.
#   - Window closed, not running, or started for an older desktop session: stop, clear the
#     UI's GPU caches (left corrupt when WSL kills it), start with this session's display.
#     A full restart is the only way back once the window is closed: in this setup the
#     running UI can't open a new window (tray, icon and second instance all fail), and
#     the UI can't be restarted on its own - killing it stops the whole service.
set -u
ENV_FILE="$HOME/.config/docker-desktop-rdp.env"
ACTIVE_ENV="$HOME/.config/docker-desktop-rdp.env.active"
[ -f "$ENV_FILE" ] || exit 0
val() { sed -n "s/^$1=//p" "$ENV_FILE" | head -1; }

# The dashboard's renderer process only exists while its window is open.
if systemctl --user is-active --quiet docker-desktop && cmp -s "$ENV_FILE" "$ACTIVE_ENV" &&
   pgrep -u "$(id -u)" -f '^/opt/docker-desktop/Docker Desktop --type=renderer' >/dev/null; then
  # Launching the UI binary again makes the running one (Electron single instance) raise it.
  exec systemd-run --user --collect --quiet \
    -E DISPLAY="$(val DISPLAY)" -E XAUTHORITY="$(val XAUTHORITY)" \
    -E WAYLAND_DISPLAY="$(val WAYLAND_DISPLAY)" -E XDG_CURRENT_DESKTOP="$(val XDG_CURRENT_DESKTOP)" \
    -E XDG_SESSION_TYPE="$(val XDG_SESSION_TYPE)" \
    "/opt/docker-desktop/Docker Desktop" --name=dashboard
fi

# Only clear the caches if the stop worked - never under a running UI.
systemctl --user stop docker-desktop &&
  (cd "$HOME/.config/Docker Desktop" 2>/dev/null &&
    rm -rf GPUCache GPUPersistentCache DawnGraphiteCache DawnWebGPUCache "Code Cache")
cp -f "$ENV_FILE" "$ACTIVE_ENV"
systemctl --user start docker-desktop
HANDLE
  chmod +x "$HANDLER"
}

write_request_units() {
  mkdir -p "$UNIT_DIR"
  cat > "$UNIT_DIR/docker-desktop-rdp.path" <<EOF
[Unit]
Description=Open Docker Desktop when the RDP desktop asks

[Path]
PathModified=$REQUEST_FILE
Unit=docker-desktop-rdp.service

[Install]
WantedBy=default.target
EOF
  cat > "$UNIT_DIR/docker-desktop-rdp.service" <<EOF
[Unit]
Description=Open or start Docker Desktop for the RDP desktop

[Service]
Type=oneshot
ExecStart=$HANDLER
EOF
}

do_desktop() {
  [ -x /opt/docker-desktop/bin/docker-desktop ] || { warn "Docker Desktop not installed - run this script with: install"; exit 1; }

  say "Installing launcher: $LAUNCHER"
  write_launcher

  say "Copying icon into \$HOME (the RDP session can't see /opt)"
  if [ -e "$(dirname "$ICON")" ] && [ ! -w "$(dirname "$ICON")" ]; then
    sudo chown -R "$USER:$USER" "$HOME/.local/share/icons"
  fi
  mkdir -p "$(dirname "$ICON")"
  cp -f /opt/docker-desktop/share/icon.original.png "$ICON"
  chmod 644 "$ICON"

  say "Creating app-grid entry: $APP_FILE"
  mkdir -p "$(dirname "$APP_FILE")"
  cat > "$APP_FILE" <<EOF
[Desktop Entry]
Name=Docker Desktop
Comment=Docker Desktop for Linux
Exec=$LAUNCHER
Icon=$ICON
Type=Application
Keywords=container;docker;
Categories=Development;
StartupWMClass=Docker Desktop
EOF

  say "Adding autostart on RDP login"
  for d in "${AUTOSTART_DIRS[@]}"; do
    mkdir -p "$d"
    cat > "$d/docker-desktop-rdp.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Docker Desktop (RDP)
Exec=$LAUNCHER
Icon=$ICON
X-GNOME-Autostart-enabled=true
NoDisplay=true
EOF
  done

  say "Adding systemd drop-in so the service uses the RDP display"
  mkdir -p "$(dirname "$DROPIN")"
  cat > "$DROPIN" <<'EOF'
[Service]
EnvironmentFile=-%h/.config/docker-desktop-rdp.env
EOF
  say "Adding docker-desktop-rdp.path (opens Docker Desktop when the desktop asks)"
  write_request_units
  user_systemctl daemon-reload
  user_systemctl enable docker-desktop >/dev/null 2>&1 || true
  user_systemctl enable --now docker-desktop-rdp.path >/dev/null
}

# ---------------------------------------------------------------- runtime helpers
# Grab the live RDP session's env from its gnome-shell (works from any WSL terminal).
refresh_env_from_session() {
  local pid
  pid=$(ps -u "$UIDN" -o pid=,args= | awk '$2=="gnome-shell"{print $1; exit}')
  if [ -z "$pid" ]; then
    warn "No RDP desktop session found (gnome-shell not running). Connect to the RDP desktop first."
    return 1
  fi
  local get; get() { tr '\0' '\n' < "/proc/$pid/environ" | grep -m1 "^$1=" | cut -d= -f2- || true; }
  local rt wl xa
  rt=$(get XDG_RUNTIME_DIR); rt=${rt:-$SESSION_RUNTIME}
  wl=$(get WAYLAND_DISPLAY); wl=${wl:-wayland-0}; case "$wl" in /*) ;; *) wl="$rt/$wl" ;; esac
  xa=$(ls "$rt"/.mutter-Xwaylandauth.* 2>/dev/null | head -1 || true)
  mkdir -p "$(dirname "$ENV_FILE")"
  cat > "$ENV_FILE" <<EOF
DISPLAY=:0
XAUTHORITY=$xa
WAYLAND_DISPLAY=$wl
XDG_CURRENT_DESKTOP=$(cd=$(get XDG_CURRENT_DESKTOP); echo "${cd:-ubuntu:GNOME}")
XDG_SESSION_TYPE=wayland
DBUS_SESSION_BUS_ADDRESS=$(get DBUS_SESSION_BUS_ADDRESS)
EOF
}

# Electron's GPU/shader caches get corrupted when WSL shuts down under a running Docker
# Desktop (wsl --shutdown, checkpoints, reboots). The UI then starts but never shows its
# window ("Docker Desktop couldn't open a window"). They're only caches, so clear them
# whenever Docker Desktop is stopped for a full start.
clear_ui_gpu_cache() {
  local dir="$HOME/.config/Docker Desktop"
  [ -d "$dir" ] || return 0
  (cd "$dir" && rm -rf GPUCache GPUPersistentCache DawnGraphiteCache DawnWebGPUCache "Code Cache")
}

do_restart() {
  refresh_env_from_session
  say "Restarting Docker Desktop"
  user_systemctl daemon-reload
  user_systemctl stop docker-desktop
  clear_ui_gpu_cache
  cp -f "$ENV_FILE" "$ACTIVE_ENV"   # the handler compares against this to decide show vs restart
  user_systemctl start docker-desktop
  say "Waiting for the engine..."
  for _ in $(seq 1 60); do docker info >/dev/null 2>&1 && break; sleep 2; done
  docker info >/dev/null 2>&1 && say "Engine ready - window should be on the RDP desktop" || warn "Engine not ready yet; check with: docker info"
}

# Same path as clicking the icon: show the window if Docker Desktop is running for this
# desktop session, otherwise (not running, or started for an older session) restart it.
do_open() {
  [ -x "$HANDLER" ] || { do_restart; return; }
  refresh_env_from_session
  say "Opening Docker Desktop"
  XDG_RUNTIME_DIR="/run/user/$UIDN" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$UIDN/bus" "$HANDLER"
}

do_stop() { say "Stopping Docker Desktop"; user_systemctl stop docker-desktop; }

do_status() {
  user_systemctl status docker-desktop --no-pager 2>&1 | head -5 || true
  echo; docker version --format 'Engine: {{.Server.Version}}' 2>/dev/null || echo "Engine: not reachable"
  echo; docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null || true
}

do_test() {
  mkdir -p "$TEST_DIR"
  cat > "$TEST_DIR/index.html" <<'HTML'
<!doctype html>
<html><head><meta charset="utf-8"><title>Docker test: dice roller</title>
<style>
 body{font-family:system-ui,sans-serif;background:#0b1d33;color:#e8f1fb;display:grid;place-items:center;height:100vh;margin:0}
 .card{text-align:center}.die{font-size:160px;line-height:1;margin:20px 0}
 button{font-size:20px;padding:12px 28px;border:0;border-radius:8px;background:#2496ed;color:#fff;cursor:pointer}
 p{opacity:.7}
</style></head><body><div class="card">
 <h1>🐳 Served from a Docker container</h1>
 <div class="die" id="die">🎲</div>
 <button onclick="roll()">Roll the dice</button>
 <p id="msg">nginx:alpine, running in Docker Desktop on your Ubuntu</p>
</div><script>
 const f=["⚀","⚁","⚂","⚃","⚄","⚅"];
 function roll(){const n=Math.floor(Math.random()*6);die.textContent=f[n];msg.textContent="You rolled a "+(n+1)}
</script></body></html>
HTML
  docker rm -f dice-roller >/dev/null 2>&1 || true
  docker run -d --name dice-roller --restart unless-stopped -p 8080:80 \
    -v "$TEST_DIR":/usr/share/nginx/html:ro nginx:alpine >/dev/null
  say "Test running: http://localhost:8080 (open it in your Windows browser)"
}

do_test_rm() { docker rm -f dice-roller >/dev/null 2>&1 && say "Removed dice-roller" || warn "dice-roller not found"; }

# ---------------------------------------------------------------- main
case "${1:-all}" in
  all)      do_install; do_desktop; do_restart ;;
  install)  do_install ;;
  desktop)  do_desktop ;;
  open)     do_open ;;
  restart)  do_restart ;;
  stop)     do_stop ;;
  status)   do_status ;;
  test)     do_test ;;
  test-rm)  do_test_rm ;;
  -h|--help|help) usage ;;
  *) warn "Unknown command: $1"; usage; exit 1 ;;
esac
