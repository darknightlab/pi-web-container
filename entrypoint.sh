#!/usr/bin/env bash
set -euo pipefail

container_user=${CONTAINER_USER:-pi}
if ! [[ $container_user =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
  echo "[entrypoint] Invalid CONTAINER_USER value: $container_user" >&2
  exit 2
fi
if [ "$container_user" = root ]; then
  echo "[entrypoint] CONTAINER_USER must not be root; use a separate login alias." >&2
  exit 2
fi

export CONTAINER_USER=$container_user
export HOME="/home/$container_user"
export USER=$container_user
export LOGNAME=$container_user

# The process remains uid/gid 0 inside this development container. Add a
# configurable login alias so tools display the requested identity and use its
# own persistent home directory. /etc belongs to the container's writable layer,
# so this setup is idempotent across restarts of the same container.
passwd_entry="$container_user:x:0:0:PI container user:$HOME:/nix/var/nix/profiles/runtime/bin/bash"
existing_passwd=$(grep -E "^$container_user:" /etc/passwd || true)
if [ -n "$existing_passwd" ] && [ "$existing_passwd" != "$passwd_entry" ]; then
  echo "[entrypoint] CONTAINER_USER already has an incompatible passwd entry: $container_user" >&2
  exit 2
fi
if [ -z "$existing_passwd" ]; then
  { printf '%s\n' "$passwd_entry"; cat /etc/passwd; } > /tmp/passwd
  install -m 644 /tmp/passwd /etc/passwd
  rm -f /tmp/passwd
fi

group_entry="$container_user:x:0:"
existing_group=$(grep -E "^$container_user:" /etc/group || true)
if [ -n "$existing_group" ] && [ "$existing_group" != "$group_entry" ]; then
  echo "[entrypoint] CONTAINER_USER already has an incompatible group entry: $container_user" >&2
  exit 2
fi
if [ -z "$existing_group" ]; then
  { printf '%s\n' "$group_entry"; cat /etc/group; } > /tmp/group
  install -m 644 /tmp/group /etc/group
  rm -f /tmp/group
fi

sudoers_entry="$container_user ALL=(ALL:ALL) NOPASSWD: ALL"
grep -Fqx "$sudoers_entry" /etc/sudoers || printf '\n%s\n' "$sudoers_entry" >> /etc/sudoers
chmod 440 /etc/sudoers
install -d -m 700 "$HOME"

state=/tmp/pi-web-container
rm -rf "$state"
install -d -m 700 "$state" "$state/supervisor.d"

# Every supervised desktop process, including computer-use-linux MCP processes
# spawned by Pi, inherits these Wayland and D-Bus session variables. AT-SPI is
# activated on demand through the D-Bus service files provided by the base image.
export XDG_RUNTIME_DIR="$state/runtime"
install -d -m 700 "$XDG_RUNTIME_DIR"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$state/session-bus.sock"
export WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-wayland-0}
export XDG_SESSION_TYPE=wayland
export XDG_CURRENT_DESKTOP=wlroots
export WLR_BACKENDS=headless
export WLR_RENDERER=pixman
export WLR_HEADLESS_OUTPUTS=1
export GDK_BACKEND=wayland,x11
export GSK_RENDERER=cairo
export GTK_A11Y=atspi
export ACCESSIBILITY_ENABLED=1
export QT_ACCESSIBILITY=1
export QT_QPA_PLATFORM="wayland;xcb"
export SDL_VIDEODRIVER=wayland,x11
export MOZ_ENABLE_WAYLAND=1
export ELECTRON_OZONE_PLATFORM_HINT=auto

parse_bool() {
  local name=$1
  local value=$2
  case ${value,,} in
    1 | true | yes | on) printf '1' ;;
    0 | false | no | off) printf '0' ;;
    *)
      echo "[entrypoint] Invalid $name value: $value" >&2
      exit 2
      ;;
  esac
}

validate_port() {
  local name=$1
  local value=$2
  if ! [[ $value =~ ^[0-9]+$ ]] || [ "$value" -lt 1 ] || [ "$value" -gt 65535 ]; then
    echo "[entrypoint] Invalid $name value: $value" >&2
    exit 2
  fi
}

paseo_enabled=$(parse_bool PASEO_ENABLED "${PASEO_ENABLED:-true}")
novnc_enabled=$(parse_bool NOVNC_ENABLED "${NOVNC_ENABLED:-true}")

export PI_WEB_PORT=${PI_WEB_PORT:-30141}
export PASEO_PORT=${PASEO_PORT:-6767}
validate_port PI_WEB_PORT "$PI_WEB_PORT"
validate_port PASEO_PORT "$PASEO_PORT"

# Accept DESKTOP_RESOLUTION=WxH and remain backwards-compatible with legacy
# XVFB_RESOLUTION=WxHxD from existing .env files.
raw_resolution=${DESKTOP_RESOLUTION:-${XVFB_RESOLUTION:-1920x1080}}
if [[ $raw_resolution =~ ^([1-9][0-9]*x[1-9][0-9]*)(x[1-9][0-9]*)?$ ]]; then
  export DESKTOP_RESOLUTION="${BASH_REMATCH[1]}"
else
  echo "[entrypoint] Invalid DESKTOP_RESOLUTION value: $raw_resolution" >&2
  exit 2
fi

install -d -m 700 "$HOME"
mkdir -p "$HOME/.pi/agent"
[ "$paseo_enabled" -eq 0 ] || mkdir -p "$HOME/.paseo"

seed=/usr/share/pi-web-container/seed/pi-agent
seed_state="$HOME/.pi/agent/.seed-state"
install -d -m 700 "$seed_state"

file_hash() {
  sha256sum "$1" | cut -d ' ' -f 1
}

update_seed() {
  local file=$1
  local mode=${2:-update}
  case "$mode" in
    update|overwrite) ;;
    *) printf 'Invalid seed mode: %s\n' "$mode" >&2; return 1 ;;
  esac
  local source=${3:-"$seed/$file"}
  local target=${4:-"$HOME/.pi/agent/$file"}
  local stamp="$seed_state/$file.sha256"
  local update=0

  if [ "$mode" = overwrite ] || [ ! -e "$target" ]; then
    update=1
  elif [ -e "$stamp" ] && [ "$(file_hash "$target")" = "$(cat "$stamp")" ]; then
    update=1
  fi

  if [ "$update" -eq 1 ]; then
    install -d -m 700 "$(dirname "$target")" "$(dirname "$stamp")"
    install -m 600 "$source" "$target"
    file_hash "$target" > "$stamp"
  fi
}

# Optional source and target arguments support presets outside the Pi agent directory.
update_seed playwright/cli.config.json overwrite \
  /usr/share/pi-web-container/seed/playwright/cli.config.json \
  "$HOME/.playwright/cli.config.json"

desktop_seed=/usr/share/pi-web-container/seed/desktop
update_seed desktop/gtk-3.0/settings.ini update \
  "$desktop_seed/gtk-3.0/settings.ini" \
  "$HOME/.config/gtk-3.0/settings.ini"
# GTK 4 reads its own settings.ini. Without a dconf backend the gsettings
# icon-theme set in service.sh never reaches GTK 4 apps, which then fall back
# to Adwaita, so this file is what actually applies the Yaru theme to Nautilus,
# GNOME Console and Ironbar.
update_seed desktop/gtk-4.0/settings.ini update \
  "$desktop_seed/gtk-4.0/settings.ini" \
  "$HOME/.config/gtk-4.0/settings.ini"
update_seed desktop/labwc/rc.xml update \
  "$desktop_seed/labwc/rc.xml" \
  "$HOME/.config/labwc/rc.xml"
update_seed desktop/labwc/menu.xml update \
  "$desktop_seed/labwc/menu.xml" \
  "$HOME/.config/labwc/menu.xml"
update_seed desktop/waybar/top.jsonc update \
  "$desktop_seed/waybar/top.jsonc" \
  "$HOME/.config/waybar/top.jsonc"
update_seed desktop/waybar/top.css update \
  "$desktop_seed/waybar/top.css" \
  "$HOME/.config/waybar/top.css"
update_seed desktop/ironbar/config.json update \
  "$desktop_seed/ironbar/config.json" \
  "$HOME/.config/ironbar/config.json"
update_seed desktop/ironbar/style.css update \
  "$desktop_seed/ironbar/style.css" \
  "$HOME/.config/ironbar/style.css"
update_seed desktop/applications/chromium-browser.desktop update \
  "$desktop_seed/applications/chromium-browser.desktop" \
  "$HOME/.local/share/applications/chromium-browser.desktop"
update_seed desktop/fuzzel/fuzzel.ini update \
  "$desktop_seed/fuzzel/fuzzel.ini" \
  "$HOME/.config/fuzzel/fuzzel.ini"
update_seed desktop/wallpaper.jpg update \
  "$desktop_seed/wallpaper.jpg" \
  "$HOME/.config/desktop/wallpaper.jpg"

# update preserves user edits; overwrite always replaces the target.
for file in settings.json models.json mcp.json agents/settings.json; do
  update_seed "$file" update
done

for file in instructions.md agents/general-purpose.md agents/general-purpose-read-only.md agents/review.md; do
  update_seed "$file" overwrite
done

if ! node "$seed/environment.mjs" "$state/environment.md" "$paseo_enabled"; then
  echo "[entrypoint] Failed to generate environment.md." >&2
  exit 1
fi
install -m 600 "$state/environment.md" "$HOME/.pi/agent/environment.md"
rm -f "$seed_state/environment.md.sha256"

agents="$HOME/.pi/agent/AGENTS.md"
candidate="$state/AGENTS.md"

cat "$HOME/.pi/agent/environment.md" > "$candidate"
if [ -s "$HOME/.pi/agent/instructions.md" ]; then
  printf '\n' >> "$candidate"
  cat "$HOME/.pi/agent/instructions.md" >> "$candidate"
fi

install -m 600 "$candidate" "$agents"
rm -f "$seed_state/AGENTS.md.sha256"

if [ "$paseo_enabled" -eq 1 ]; then
  cat > "$state/supervisor.d/paseo.conf" <<'EOF'
[program:paseo]
command=/usr/local/libexec/pi-web-container/service paseo
priority=30
autostart=true
autorestart=true
startsecs=3
startretries=30
stopsignal=TERM
stopwaitsecs=20
stopasgroup=true
killasgroup=true
redirect_stderr=true
stdout_logfile=/dev/fd/1
stdout_logfile_maxbytes=0

[program:paseo-pair]
command=/usr/local/libexec/pi-web-container/service paseo-pair
priority=40
autostart=true
autorestart=false
startsecs=0
startretries=0
exitcodes=0
stopsignal=TERM
stopwaitsecs=5
stopasgroup=true
killasgroup=true
redirect_stderr=true
stdout_logfile=/dev/fd/1
stdout_logfile_maxbytes=0
EOF
else
  echo "[entrypoint] Paseo is disabled."
fi

if [ "$novnc_enabled" -eq 1 ]; then
  export NOVNC_BIND_ADDR=${NOVNC_BIND_ADDR:-127.0.0.1}
  export NOVNC_PORT=${NOVNC_PORT:-6080}
  export VNC_INTERNAL_PORT=${VNC_INTERNAL_PORT:-5900}
  validate_port NOVNC_PORT "$NOVNC_PORT"
  validate_port VNC_INTERNAL_PORT "$VNC_INTERNAL_PORT"

  # VNC authentication is optional. An authenticated ingress (Cloudflare
  # Access, Tailscale, an SSH tunnel, ...) usually fronts the desktop, and Pi
  # Web embeds noVNC behind its own login. When VNC_PASSWORD is empty wayvnc
  # starts without authentication on loopback only.
  if [ -n "${VNC_PASSWORD:-}" ]; then
    if [ "${#VNC_PASSWORD}" -lt 8 ]; then
      echo "[entrypoint] VNC_PASSWORD must contain at least eight bytes when set." >&2
      exit 2
    fi
    printf '%s\n' "$VNC_PASSWORD" > "$state/vnc-password"
    chmod 600 "$state/vnc-password"
  else
    rm -f "$state/vnc-password"
  fi

  # Embed the virtual desktop in Pi Web through its own origin. /api/vnc reads
  # PI_WEB_VNC_URL at runtime; the noVNC proxy target is baked into the Pi Web
  # build (see the PI_WEB_VNC_TARGET build arg in the Dockerfile).
  export PI_WEB_VNC_URL=${PI_WEB_VNC_URL:-/vnc/vnc.html?autoconnect=1&resize=scale}
  if [ -n "${VNC_PASSWORD:-}" ]; then
    export PI_WEB_VNC_PASSWORD="$VNC_PASSWORD"
  fi
  unset VNC_PASSWORD

  cat > "$state/supervisor.d/novnc.conf" <<'EOF'
[program:wayvnc]
command=/usr/local/libexec/pi-web-container/service wayvnc
priority=30
autostart=true
autorestart=true
startsecs=1
startretries=30
stopsignal=TERM
stopwaitsecs=10
stopasgroup=true
killasgroup=true
redirect_stderr=true
stdout_logfile=/dev/fd/1
stdout_logfile_maxbytes=0

[program:novnc]
command=/usr/local/libexec/pi-web-container/service novnc
priority=40
autostart=true
autorestart=true
startsecs=1
startretries=30
stopsignal=TERM
stopwaitsecs=10
stopasgroup=true
killasgroup=true
redirect_stderr=true
stdout_logfile=/dev/fd/1
stdout_logfile_maxbytes=0
EOF
else
  echo "[entrypoint] noVNC is disabled."
fi

# Ensure Playwright MCP --extension has a stable token exported in the
# environment (referenced via ${PLAYWRIGHT_MCP_EXTENSION_TOKEN} in mcp.json so
# the seeded config stays static) and synced into Chromium's Local Storage.
pw_token_file="$HOME/.pi/agent/playwright-extension-token"
if [ -z "${PLAYWRIGHT_MCP_EXTENSION_TOKEN:-}" ]; then
  if [ -s "$pw_token_file" ]; then
    PLAYWRIGHT_MCP_EXTENSION_TOKEN=$(tr -d '\r\n' < "$pw_token_file")
  else
    PLAYWRIGHT_MCP_EXTENSION_TOKEN=$(node -e 'process.stdout.write(require("node:crypto").randomBytes(32).toString("base64url"))')
    printf '%s\n' "$PLAYWRIGHT_MCP_EXTENSION_TOKEN" > "$pw_token_file"
    chmod 600 "$pw_token_file"
  fi
fi
export PLAYWRIGHT_MCP_EXTENSION_TOKEN
if [ -x /usr/local/libexec/pi-web-container/sync-playwright-token.mjs ]; then
  node /usr/local/libexec/pi-web-container/sync-playwright-token.mjs \
    "$HOME/.config/chromium/Default/Local Storage/leveldb" \
    "$PLAYWRIGHT_MCP_EXTENSION_TOKEN" \
    || echo "[entrypoint] warning: failed to sync Playwright extension token into Chromium Local Storage" >&2
fi

exec supervisord -c /etc/supervisord.conf
