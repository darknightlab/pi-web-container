# pi-web-container

A rootless Podman/Docker container running:

- [PI Web](https://github.com/agegr/pi-web): browser UI for Pi sessions
- [Paseo](https://paseo.sh): optional Web, mobile, desktop, and CLI access to coding agents
- [Pi](https://github.com/earendil-works/pi): coding agent used by both services
- A persistent headless Wayland desktop (`sway` + `waybar` + `wayvnc`) with a D-Bus/AT-SPI accessibility session
- [`cua-driver`](https://github.com/trycua/cua) and Playwright MCP for desktop/browser automation
- Optional password-protected noVNC access to the virtual desktop

When enabled, Paseo shares the same Pi configuration and sessions as PI Web. The application image builds on `ghcr.io/canoziia/agent-infra-container:nix`.

## Start

```bash
cp .env.example .env
podman compose up -d
podman compose logs -f
```

Docker Compose works too:

```bash
docker compose up -d
docker compose logs -f
```

Open:

- PI Web: <http://127.0.0.1:30141>
- Paseo: <http://127.0.0.1:6767>

The default image is:

```text
ghcr.io/darknightlab/pi-web-container:main
```

Compose uses host networking by default, while both services bind to `127.0.0.1`. This keeps the host-networked services accessible only from the host loopback interface.

For bridge networking, remove `network_mode: host`, uncomment the `ports:` block in `compose.yml`, and set:

```dotenv
CONTAINER_BIND_ADDR=0.0.0.0
```

A bridge container listening only on its own `127.0.0.1` cannot receive traffic forwarded to its container IP.

## PI Web

Open <http://127.0.0.1:30141> to browse and resume Pi sessions, configure models, inspect files, and use Git worktrees.

A new home starts with anonymous OpenCode Free models and the same initial Pi package configuration shipped by this repository. The seeded `settings.json`, `models.json`, `mcp.json`, and `agents/settings.json` follow upstream image updates as long as you have not edited them; once you customize a file (or your persistent home predates the seed stamp), it is preserved and left untouched. `instructions.md`, `agents/general-purpose.md`, `agents/general-purpose-read-only.md`, and `agents/review.md` are overwritten from the image on every start, even if you have edited them. `$HOME/.playwright/cli.config.json` also uses `overwrite` on every start. The agent presets include `general-purpose`, `general-purpose-read-only`, read-only `review`, and agent settings with a concurrency limit of 10. The entrypoint's `update_seed <file> [mode] [source] [target]` supports `update` (the default: install missing files and update unchanged seeded files while preserving user edits) and `overwrite` (always replace the target). `settings.json`, `models.json`, `mcp.json`, and `agents/settings.json` use `update`; `instructions.md`, `agents/general-purpose.md`, `agents/general-purpose-read-only.md`, and `agents/review.md` use `overwrite`. `environment.md` and `AGENTS.md` are regenerated on every start from the generated environment plus your `instructions.md`.

Useful commands:

```bash
podman compose exec pi-web pi
podman compose exec pi-web pi --list-models
podman compose exec pi-web pi config
```

## Virtual desktop

A headless Wayland session (`sway` + `waybar` + `swaybg` + `fuzzel`) runs on `WAYLAND_DISPLAY=wayland-0` inside a private `XDG_RUNTIME_DIR`, sized to `DESKTOP_RESOLUTION` (default `1920x1080`; legacy `XVFB_RESOLUTION` values are also accepted). Chromium runs natively on Wayland via `/usr/local/libexec/pi-web-container/chromium-wrapper`, and Playwright MCP connects to it via `--extension` using a persistent profile under `$HOME/.config/chromium`.

noVNC is enabled by default, loopback-only and passwordless; noVNC listens on
`127.0.0.1:6080` and `wayvnc` on `127.0.0.1:5900`. To turn it off set:

```dotenv
NOVNC_ENABLED=false
```

To keep it on but require a password:

```dotenv
NOVNC_BIND_ADDR=127.0.0.1
VNC_PASSWORD=change-me
```

`VNC_PASSWORD` is optional. When it is empty, `wayvnc` starts without authentication on loopback only; use
that together with an authenticated ingress (Cloudflare Access, Tailscale, an
SSH tunnel). When it is set it must be at least eight bytes and is also handed
to the embedded Pi Web viewer so it can autoconnect.

### Desktop language

The desktop is English by default. The image ships glibc locale data for
`en_US.UTF-8` and `zh_CN.UTF-8` and defaults to `LANG=C.UTF-8`, so a Chinese
desktop is one line of `.env`:

```dotenv
CONTAINER_LANG=zh_CN.UTF-8
```

That reaches GTK 3, GTK 4 (Nautilus, GNOME Console, Ironbar), Waybar and CLI
tools, because `compose.yml` passes it as `LANG` and the image points
`LOCALE_ARCHIVE` at its locale archive. `LANG=en_US.UTF-8` plus
`LANGUAGE=zh_CN:zh` translates the UI while keeping English number and date
formatting; `C.UTF-8` cannot be combined with `LANGUAGE`, because glibc's
gettext ignores `LANGUAGE` in the C locale.

With `NOVNC_ENABLED=true`, PI Web also proxies noVNC under its own origin at
`/vnc/` and adds a **virtual desktop** button next to the terminal button in the
file explorer header, which opens noVNC in the right-hand panel. This works in
a plain `next start` because Next forwards the noVNC `websock` WebSocket upgrade
for the `/vnc/*` rewrite. The proxy target is baked into the PI Web build and
defaults to `http://127.0.0.1:6080`; if you change `NOVNC_PORT`, rebuild with
`--build-arg PI_WEB_VNC_TARGET=http://127.0.0.1:<port>`.

You can still open <http://127.0.0.1:6080/vnc.html> directly. The raw VNC server
always binds to loopback and Compose never publishes it. With host networking it
is host-local on port 5900; change `VNC_INTERNAL_PORT` if that port is already
occupied. For remote standalone noVNC access, use a protected tunnel. For bridge
networking, set `NOVNC_BIND_ADDR=0.0.0.0` and publish port 6080.

## Desktop automation (`cua-driver`)

Pi's seeded MCP configuration (`mcp.json`) starts
`/usr/local/libexec/pi-web-container/cua-driver-mcp` over stdio, a thin wrapper
around `cua-driver mcp`. The wrapper exports
`CUA_DRIVER_RS_ENABLE_WAYLAND=1` and resolves `SWAYSOCK` from
`XDG_RUNTIME_DIR`, because sway names its IPC socket after its pid.

That IPC socket is what makes pixel and keyboard input work at all: on Wayland
a driver has no protocol to prove which window is focused, so `cua-driver`
verifies and activates the exact target through `swaymsg` first and refuses to
send anything when it cannot. It inherits the container's Wayland
(`WAYLAND_DISPLAY`, `XDG_RUNTIME_DIR`) and D-Bus session environment, and AT-SPI
covers semantic element actions beside the browser-focused Playwright MCP
server.

The base image installs `cua-driver` but does not start it. Pi owns the MCP
process, while this runtime image owns `sway`, `waybar`, `wayvnc`, and service
supervision.

### Why sway and not labwc

`labwc` exposes no control IPC at all, so on that compositor `cua-driver` can
only observe windows and drive accessibility elements; every pixel click and
keystroke is refused with `foreground_unavailable`. Sway provides `swaymsg`,
which is the minimum a Wayland compositor has to offer for verified input. The
cost is that sway tiles, so `seed/desktop/sway/config` floats every window and
the dock hides itself from window geometry rather than from a "maximized" state
that sway does not have.

## Paseo

Open <http://127.0.0.1:6767> for the Paseo Web UI. To run PI Web without Paseo, set `PASEO_ENABLED=false` in `.env`; this skips the server and first-run pairing without deleting existing Paseo data.

On first start, the container log prints a pairing QR code and link for the Paseo mobile or desktop app:

```bash
podman compose logs -f
```

Print the pairing information again:

```bash
podman compose exec pi-web paseo daemon pair --relay
```

Useful commands:

```bash
podman compose exec pi-web paseo daemon status
podman compose exec pi-web paseo provider diagnostic pi
podman compose exec pi-web sh -lc 'paseo project create "$HOME"'
podman compose exec pi-web paseo run "your task"
podman compose exec pi-web paseo ls -a -g
```

Paseo supports Pi natively. Sessions created through Paseo use the same Pi data and can also appear in PI Web.

## Configuration

Edit `.env` before starting the container.

Common options:

| Variable               | Purpose                                                                                                      |
| ---------------------- | ------------------------------------------------------------------------------------------------------------ |
| `PI_WEB_IMAGE`         | Container image                                                                                              |
| `CONTAINER_USER`       | Login alias and home-directory name created by the entrypoint; defaults to `pi`                              |
| `CONTAINER_BIND_ADDR`  | Service listen address; `127.0.0.1` for host mode, `0.0.0.0` for bridge mode                                 |
| `PI_WEB_BIND_ADDR`     | Bridge-mode host publish address                                                                             |
| `PI_WEB_PORT`          | PI Web listen port; defaults to `30141`                                                                      |
| `PASEO_PORT`           | Paseo listen port; defaults to `6767`                                                                        |
| `PASEO_ENABLED`        | Enable the Paseo server and first-run pairing; defaults to `true`                                            |
| `DESKTOP_RESOLUTION`   | Headless Wayland output resolution (`WxH`); defaults to `1920x1080` (legacy `XVFB_RESOLUTION` also accepted) |
| `NOVNC_ENABLED`        | Enable `wayvnc` and noVNC; defaults to `true`                                                                |
| `NOVNC_BIND_ADDR`      | noVNC listen address; defaults to `127.0.0.1`                                                                |
| `NOVNC_PORT`           | noVNC listen port and bridge-mode container port; defaults to `6080`                                         |
| `NOVNC_PUBLISH_ADDR`   | Bridge-mode host publish address for noVNC                                                                   |
| `VNC_INTERNAL_PORT`    | Loopback-only raw VNC port; defaults to `5900` and is never published by Compose                             |
| `VNC_PASSWORD`         | Optional; at least eight bytes when set. Empty starts `wayvnc` without auth on loopback only                 |
| `PI_WEB_PASSWORD`      | PI Web Basic Auth password; username is `pi`                                                                 |
| `PI_WEB_ALLOWED_HOSTS` | Additional PI Web hostnames                                                                                  |
| `PASEO_PASSWORD`       | Paseo direct-connection password                                                                             |
| `PASEO_HOSTNAMES`      | Additional Paseo hostnames                                                                                   |
| `PASEO_RELAY_ENDPOINT` | Custom relay endpoint in `host:port` form                                                                    |
| `PASEO_RELAY_USE_TLS`  | Set to `true` for a custom TLS relay                                                                         |

For a custom relay:

```dotenv
PASEO_RELAY_ENDPOINT=relay.example.com:443
PASEO_RELAY_USE_TLS=true
```

See `.env.example` for all supported variables.

## Persistent data

Compose mounts:

```text
./data/home  ->  /home
```

The entrypoint creates `/home/$CONTAINER_USER` on first start and exports it as `HOME`; the default is `/home/pi`. Changing `CONTAINER_USER` selects a different persistent home under the same volume. Back up `./data/home` to preserve Pi sessions, credentials, Paseo pairing state, settings, and projects.

## Update

```bash
podman compose pull
podman compose up -d
```

For Docker:

```bash
docker compose pull
docker compose up -d
```

## Build locally

The build configuration is included in `compose.yml`:

```bash
podman compose build
podman compose up -d
```

The Dockerfile extends `ghcr.io/canoziia/agent-infra-container:nix`, fetches the official `agegr/pi-web` repository at the `main` ref, applies every `*.patch` file from the repository-owned `patches/pi-web/` directory, then builds, packs, and installs PI Web globally under `/usr/local`. This keeps local fixes as small, rebaseable patches instead of a long-lived fork. The Pi CLI is not pinned separately: it is installed at the exact `@earendil-works/pi-coding-agent` version the PI Web build uses, so the terminal `pi`, Paseo's Pi provider, and PI Web's session engine never skew. Every `*.patch` file in `patches/pi-coding-agent/` is then applied with `patch -p1` to both installed copies of that package (PI Web's SDK and the CLI). These patches target the published `dist/` files of one SDK version, so an SDK bump that changes them stops the build until the patch is rebased or removed. Paseo's version is pinned by `npm/runtime/package-lock.json` for reproducible image builds.

CI resolves `agegr/pi-web` `main` to a commit SHA and passes it as `PI_WEB_REF`, so the build cache is reused until upstream moves. A local build with the default `PI_WEB_REF=main` can reuse a stale cached layer; pass the current commit to pick up upstream changes:

```bash
podman compose build --build-arg PI_WEB_REF=$(git ls-remote https://github.com/agegr/pi-web.git refs/heads/main | cut -f1)
```

The defaults use the `main` branch of `agegr/pi-web`. If an upstream change makes a patch fail to apply, the build stops so you can rebase it. Patches live in `patches/pi-web/`; there are currently none active (the previous `preserve-streaming-message-on-session-resume` fix has been merged upstream).

The Pi CLI version is not pinned in this repository; it follows the `@earendil-works/pi-coding-agent` version the PI Web build resolves. To update Paseo's pinned version intentionally, change the `@getpaseo/*` versions in `npm/runtime/package.json` and regenerate the lock:

```bash
cd npm/runtime
rm package-lock.json
npm install --package-lock-only --ignore-scripts --no-audit --no-fund
```

## Stop

```bash
podman compose down
```

## Security

PI Web, Paseo, and noVNC can access or control processes with access to the mounted home directory. Host mode binds all enabled services to loopback by default. For remote access, set the relevant passwords and use HTTPS, Cloudflare Access, Tailscale, or an SSH tunnel. Never expose raw VNC port 5900.

## Licenses

PI Web and Pi are MIT licensed. Paseo is AGPL-3.0+.
