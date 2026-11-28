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
LAUNCHER="$HOME/.local/bin/start-docker-desktop-rdp.sh"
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
# Saves this session's display/D-Bus env for the service; reopens the window if running,
# otherwise (or after a new login) restarts the service with the fresh env.
SESSION_RUNTIME="${XDG_RUNTIME_DIR:-/tmp/.wt-enhanced-session-$(id -u)}"
WL="${WAYLAND_DISPLAY:-wayland-0}"
case "$WL" in /*) ;; *) WL="$SESSION_RUNTIME/$WL" ;; esac
D="${DISPLAY:-:0}"
XA="${XAUTHORITY:-$(ls "$SESSION_RUNTIME"/.mutter-Xwaylandauth.* 2>/dev/null | head -1)}"
CD="${XDG_CURRENT_DESKTOP:-ubuntu:GNOME}"
ST="${XDG_SESSION_TYPE:-wayland}"
SESSION_BUS="${DBUS_SESSION_BUS_ADDRESS:-}"

ENV_FILE="$HOME/.config/docker-desktop-rdp.env"
NEW_ENV="DISPLAY=$D
XAUTHORITY=$XA
WAYLAND_DISPLAY=$WL
XDG_CURRENT_DESKTOP=$CD
XDG_SESSION_TYPE=$ST
DBUS_SESSION_BUS_ADDRESS=$SESSION_BUS"
ENV_CHANGED=1
[ -f "$ENV_FILE" ] && [ "$(cat "$ENV_FILE")" = "$NEW_ENV" ] && ENV_CHANGED=0
mkdir -p "$(dirname "$ENV_FILE")"
printf '%s\n' "$NEW_ENV" > "$ENV_FILE"

export XDG_RUNTIME_DIR=/run/user/$(id -u)
export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus

if systemctl --user is-active --quiet docker-desktop && [ "$ENV_CHANGED" = 0 ]; then
  exec systemd-run --user --collect --quiet \
    -E DISPLAY="$D" -E XAUTHORITY="$XA" -E WAYLAND_DISPLAY="$WL" \
    -E XDG_CURRENT_DESKTOP="$CD" -E XDG_SESSION_TYPE="$ST" \
    /opt/docker-desktop/bin/docker-desktop
else
  systemctl --user daemon-reload
  # Stop, drop the UI's GPU caches (left corrupt when WSL kills it), then start.
  # Only clear the caches if the stop worked - never under a running UI.
  systemctl --user stop docker-desktop &&
    (cd "$HOME/.config/Docker Desktop" 2>/dev/null &&
      rm -rf GPUCache GPUPersistentCache DawnGraphiteCache DawnWebGPUCache "Code Cache")
  systemctl --user start docker-desktop
fi
LAUNCH
  chmod +x "$LAUNCHER"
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
  user_systemctl daemon-reload
  user_systemctl enable docker-desktop >/dev/null 2>&1 || true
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
  user_systemctl start docker-desktop
  say "Waiting for the engine..."
  for _ in $(seq 1 60); do docker info >/dev/null 2>&1 && break; sleep 2; done
  docker info >/dev/null 2>&1 && say "Engine ready - window should be on the RDP desktop" || warn "Engine not ready yet; check with: docker info"
}

do_open() {
  if user_systemctl is-active --quiet docker-desktop; then
    refresh_env_from_session
    set -a; . "$ENV_FILE"; set +a
    say "Showing Docker Desktop window"
    XDG_RUNTIME_DIR="/run/user/$UIDN" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$UIDN/bus" \
      systemd-run --user --collect --quiet \
        -E DISPLAY="$DISPLAY" -E XAUTHORITY="$XAUTHORITY" -E WAYLAND_DISPLAY="$WAYLAND_DISPLAY" \
        -E XDG_CURRENT_DESKTOP="$XDG_CURRENT_DESKTOP" -E XDG_SESSION_TYPE="$XDG_SESSION_TYPE" \
        /opt/docker-desktop/bin/docker-desktop
  else
    do_restart
  fi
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
