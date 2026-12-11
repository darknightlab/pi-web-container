#!/usr/bin/env bash
set -euo pipefail

state=/tmp/pi-web-container

start_dbus() {
  local config=/nix/var/nix/profiles/runtime/share/dbus-1/session.conf
  local socket=${DBUS_SESSION_BUS_ADDRESS#unix:path=}

  if [ "$socket" = "$DBUS_SESSION_BUS_ADDRESS" ]; then
    echo "[dbus] DBUS_SESSION_BUS_ADDRESS must use unix:path=: $DBUS_SESSION_BUS_ADDRESS" >&2
    exit 2
  fi
  if [ ! -f "$config" ]; then
    echo "[dbus] Session configuration is missing: $config" >&2
    exit 1
  fi

  rm -f "$socket"
  exec dbus-daemon \
    --config-file="$config" \
    --nofork \
    --nopidfile \
    --address="$DBUS_SESSION_BUS_ADDRESS"
}

wait_for_dbus() {
  local socket=${DBUS_SESSION_BUS_ADDRESS#unix:path=}
  until [ -S "$socket" ]; do
    sleep 0.1
  done
}

wait_for_wayland() {
  local socket="${XDG_RUNTIME_DIR}/${WAYLAND_DISPLAY:-wayland-0}"
  until [ -S "$socket" ]; do
    sleep 0.1
  done
}

configure_wayland_session() {
  wait_for_wayland
  # Set the headless output resolution once the compositor exposes HEADLESS-1.
  # sway takes it over IPC; wlr-randr stays as the path for other wlroots
  # compositors.
  local res=${DESKTOP_RESOLUTION:-1920x1080}
  local sock
  for _ in $(seq 1 50); do
    sock=""
    for candidate in "$XDG_RUNTIME_DIR"/sway-ipc.*.sock; do
      [ -S "$candidate" ] && { sock=$candidate; break; }
    done
    if [ -n "$sock" ] && SWAYSOCK="$sock" swaymsg output HEADLESS-1 resolution "$res" >/dev/null 2>&1; then
      break
    fi
    if wlr-randr --output HEADLESS-1 --custom-mode "$res" >/dev/null 2>&1; then
      break
    fi
    sleep 0.1
  done
  # Configure GNOME/GTK4 preferences and enable AT-SPI accessibility (both GSettings
  # and org.a11y.Status.IsEnabled on D-Bus so apps launched afterward expose AT-SPI trees).
  gsettings set org.gnome.desktop.interface toolkit-accessibility true >/dev/null 2>&1 || true
  # No dconf backend is installed, so gsettings lands in GLib's keyfile backend and
  # GTK 4 never reads it. The seeded ~/.config/gtk-4.0/settings.ini is what actually
  # applies the theme to GTK 4 apps; these lines still cover GTK 3 and tools that
  # read gsettings directly.
  gsettings set org.gnome.desktop.interface icon-theme 'Yaru-blue' >/dev/null 2>&1 || true
  gsettings set org.gnome.desktop.interface gtk-theme 'Yaru-blue' >/dev/null 2>&1 || true
  gsettings set org.gnome.desktop.interface font-name 'Noto Sans CJK SC 10' >/dev/null 2>&1 || true
  gsettings set org.gnome.desktop.wm.preferences button-layout 'appmenu:minimize,maximize,close' >/dev/null 2>&1 || true
  gdbus call --session \
    --dest org.a11y.Bus \
    --object-path /org/a11y/bus \
    --method org.freedesktop.DBus.Properties.Set \
    org.a11y.Status IsEnabled '<true>' >/dev/null 2>&1 || true
}

start_sway() {
  wait_for_dbus
  local display=${WAYLAND_DISPLAY:-wayland-0}
  rm -f "${XDG_RUNTIME_DIR}/${display}" "${XDG_RUNTIME_DIR}/${display}.lock"

  export WLR_BACKENDS=headless
  export WLR_RENDERER=pixman
  export WLR_HEADLESS_OUTPUTS=1
  export WLR_LIBINPUT_NO_DEVICES=1

  sway -c "$HOME/.config/sway/config" --unsupported-gpu &
  local sway_pid=$!
  trap 'kill "$sway_pid" 2>/dev/null' TERM INT

  # sway names its own socket (wayland-1 here), while every other service is
  # started with WAYLAND_DISPLAY=wayland-0, so publish sway's socket under that
  # name before the other programs start.
  local sock="" candidate
  for _ in $(seq 1 100); do
    for candidate in "$XDG_RUNTIME_DIR"/wayland-[0-9]*; do
      [ -S "$candidate" ] || continue
      [ "$(basename "$candidate")" = "$display" ] && continue
      sock=$(basename "$candidate")
      break
    done
    if [ -n "$sock" ]; then
      ln -sfn "$sock" "${XDG_RUNTIME_DIR}/${display}"
      break
    fi
    sleep 0.1
  done

  configure_wayland_session &
  wait "$sway_pid"
}

start_swaybg() {
  wait_for_wayland
  local wp="$HOME/.config/desktop/wallpaper.jpg"
  if [ -f "$wp" ]; then
    exec swaybg -i "$wp" -m fill
  fi
  exec swaybg -c '#1b1f2b'
}

start_waybar_top() {
  wait_for_wayland
  exec waybar \
    -c "$HOME/.config/waybar/top.jsonc" \
    -s "$HOME/.config/waybar/top.css"
}

start_ironbar() {
  wait_for_wayland
  if [ -x /usr/local/libexec/pi-web-container/dock-autohide.mjs ]; then
    node /usr/local/libexec/pi-web-container/dock-autohide.mjs dock &
  fi
  exec ironbar \
    --config "$HOME/.config/ironbar/config.json" \
    --theme "$HOME/.config/ironbar/style.css"
}

start_pi_web() {
  cd "$HOME"
  exec env PI_WEB_SKIP_VERSION_CHECK=1 \
    pi-web \
      --hostname "${CONTAINER_BIND_ADDR:-127.0.0.1}" \
      --port "$PI_WEB_PORT" \
      --no-open
}

start_paseo() {
  local entry=/usr/local/lib/pi-web-container/runtime/node_modules/@getpaseo/server/dist/scripts/supervisor-entrypoint.js
  cd "$HOME"
  exec env \
    PASEO_LISTEN="${CONTAINER_BIND_ADDR:-127.0.0.1}:$PASEO_PORT" \
    PASEO_NODE_ENV=production \
    PASEO_WEB_UI_ENABLED=true \
    node "$entry"
}

pair_paseo() {
  local marker="$HOME/.paseo/.pairing-shown"
  [ -e "$marker" ] && exit 0

  for _ in $(seq 1 60); do
    if curl -fsS -m 2 -o /dev/null "http://127.0.0.1:$PASEO_PORT/api/health"; then
      if paseo daemon pair --relay; then
        touch "$marker"
      fi
      exit 0
    fi
    sleep 1
  done

  echo "[entrypoint] Paseo did not become ready; pairing code was not printed." >&2
  exit 1
}

start_wayvnc() {
  wait_for_wayland
  local port=${VNC_INTERNAL_PORT:-5900}
  if [ -s "$state/vnc-password" ]; then
    local pw
    pw=$(head -n 1 "$state/vnc-password")
    local key="$state/wayvnc-rsa.pem"
    if [ ! -s "$key" ]; then
      openssl genrsa -out "$key" 2048 >/dev/null 2>&1
      chmod 600 "$key"
    fi
    cat > "$state/wayvnc.conf" <<EOF
address=127.0.0.1
port=$port
enable_auth=true
username=${CONTAINER_USER:-pi}
password=$pw
rsa_private_key_file=$key
EOF
    chmod 600 "$state/wayvnc.conf"
    exec wayvnc --config "$state/wayvnc.conf"
  fi
  exec wayvnc 127.0.0.1 "$port"
}

start_novnc() {
  exec novnc \
    --listen "${NOVNC_BIND_ADDR:-127.0.0.1}:${NOVNC_PORT:-6080}" \
    --vnc "127.0.0.1:${VNC_INTERNAL_PORT:-5900}"
}

case ${1:-} in
  dbus) start_dbus ;;
  ironbar) start_ironbar ;;
  sway) start_sway ;;
  novnc) start_novnc ;;
  paseo) start_paseo ;;
  paseo-pair) pair_paseo ;;
  pi-web) start_pi_web ;;
  swaybg) start_swaybg ;;
  waybar-top) start_waybar_top ;;
  wayvnc) start_wayvnc ;;
  *)
    echo "Usage: $0 {dbus|sway|swaybg|waybar-top|ironbar|pi-web|paseo|paseo-pair|wayvnc|novnc}" >&2
    exit 2
    ;;
esac
