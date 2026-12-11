FROM ghcr.io/canoziia/agent-infra-container:nix

# Fail during image construction if the base image does not provide the Wayland
# desktop stack and cua-driver contract consumed by this image.
# sway's wrapper falls back to dbus-run-session without a session bus, which
# exits 127 during the build, so only check that the binaries exist.
RUN cua-driver --version >/dev/null \
 && command -v sway >/dev/null \
 && command -v swaymsg >/dev/null \
 && waybar --version \
 && ironbar --version \
 && wayvnc --version \
 && command -v nautilus >/dev/null \
 && command -v kgx >/dev/null

# Build PI Web from the official source, then apply the repository-owned
# patches/pi-web/ directory on top so any local fixes can follow upstream cleanly.
ARG PI_WEB_REPOSITORY=https://github.com/agegr/pi-web.git
ARG PI_WEB_REF=1381231abe43cf14f211e63dfa64e2156bbbc594
# noVNC endpoint the Pi Web VNC panel proxies under its own origin. Keep the
# port in sync with NOVNC_PORT (the entrypoint default is 6080) or override
# this build arg.
ARG PI_WEB_VNC_TARGET=http://127.0.0.1:6080

COPY patches/pi-web/ /tmp/pi-web-patches/
WORKDIR /tmp/pi-web-src
RUN mkdir -p /tmp/pi-web-package \
 && git -C /tmp/pi-web-src init \
 && git -C /tmp/pi-web-src remote add origin "$PI_WEB_REPOSITORY" \
 && git -C /tmp/pi-web-src fetch --depth=1 origin "$PI_WEB_REF" \
 && git -C /tmp/pi-web-src checkout --detach FETCH_HEAD \
 && for patch in $(ls -1 /tmp/pi-web-patches/*.patch 2>/dev/null); do \
        echo "applying patch: $patch"; \
        git -C /tmp/pi-web-src apply --whitespace=nowarn "$patch" \
          || { echo "ERROR: patch failed to apply (rebase or remove it): $patch" >&2; exit 1; }; \
      done \
 && PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 npm ci --no-audit --no-fund \
 && NEXT_TELEMETRY_DISABLED=1 PI_WEB_VNC_TARGET="$PI_WEB_VNC_TARGET" npm run build \
 && npm pack --pack-destination /tmp/pi-web-package \
 && npm install -g --prefix /usr/local --no-audit --no-fund \
      /tmp/pi-web-package/*.tgz \
 && rm -rf /tmp/pi-web-src /tmp/pi-web-package /root/.npm

COPY npm/runtime/package.json npm/runtime/package-lock.json /usr/local/lib/pi-web-container/runtime/
COPY patches/pi-coding-agent/ /tmp/pi-coding-agent-patches/
COPY tests/sdk-projected-context.mjs /tmp/sdk-projected-context.mjs
WORKDIR /usr/local/lib/pi-web-container/runtime
# Paseo is installed from the lock. The Pi CLI is not pinned here: it is
# installed at the exact version of the SDK pi-web was built with, so the
# terminal `pi`, Paseo's Pi provider, and Pi Web's session engine never skew.
# patches/pi-coding-agent/ is applied to both installed SDK copies (Pi Web's and
# the CLI's); the patches target one SDK version's dist/ and fail the build on drift.
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund \
 && PI_VERSION=$(node -e "const {findPackageJSON}=require('node:module');const fs=require('fs');process.stdout.write(JSON.parse(fs.readFileSync(findPackageJSON('@earendil-works/pi-coding-agent','/usr/local/lib/node_modules/@agegr/pi-web/package.json'),'utf8')).version)") \
 && echo "Installing the Pi CLI at pi-web's SDK version: ${PI_VERSION}" \
 && npm install --omit=dev --ignore-scripts --no-audit --no-fund --no-save --no-package-lock "@earendil-works/pi-coding-agent@${PI_VERSION}" \
 && PI_WEB_SDK_DIR=$(node -e "const {findPackageJSON}=require('node:module');const path=require('path');process.stdout.write(path.dirname(findPackageJSON('@earendil-works/pi-coding-agent','/usr/local/lib/node_modules/@agegr/pi-web/package.json')))") \
 && PI_CLI_SDK_DIR=/usr/local/lib/pi-web-container/runtime/node_modules/@earendil-works/pi-coding-agent \
 && for dir in $(realpath "$PI_WEB_SDK_DIR" "$PI_CLI_SDK_DIR" | sort -u); do \
      for patch in $(ls -1 /tmp/pi-coding-agent-patches/*.patch 2>/dev/null); do \
        echo "applying patch: $patch -> $dir"; \
        patch -p1 --forward --batch --no-backup-if-mismatch -r - -d "$dir" < "$patch" \
          || { echo "ERROR: patch failed to apply (rebase or remove it): $patch" >&2; exit 1; }; \
      done; \
      node /tmp/sdk-projected-context.mjs "$dir" || exit 1; \
    done \
 && rm -rf /tmp/pi-coding-agent-patches /tmp/sdk-projected-context.mjs \
 && ln -s ../lib/pi-web-container/runtime/node_modules/.bin/pi /usr/local/bin/pi \
 && ln -s ../lib/pi-web-container/runtime/node_modules/.bin/paseo /usr/local/bin/paseo \
 && pi --version \
 && paseo --version \
 && node -e 'const { createRequire } = require("node:module"); const req = createRequire("/usr/local/lib/pi-web-container/runtime/node_modules/@getpaseo/server/package.json"); if (typeof req("node-pty").spawn !== "function") process.exit(1)' \
 && rm -rf /root/.npm

ENV CONTAINER_USER=pi \
    XDG_RUNTIME_DIR=/tmp/pi-web-container/runtime \
    WAYLAND_DISPLAY=wayland-0 \
    XDG_SESSION_TYPE=wayland \
    XDG_CURRENT_DESKTOP=wlroots \
    DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/pi-web-container/session-bus.sock

COPY entrypoint.sh /usr/local/bin/pi-web-entrypoint
COPY service.sh /usr/local/libexec/pi-web-container/service
COPY scripts/chromium-wrapper /usr/local/libexec/pi-web-container/chromium-wrapper
COPY scripts/dock-autohide.mjs /usr/local/libexec/pi-web-container/dock-autohide.mjs
COPY scripts/cua-driver-mcp /usr/local/libexec/pi-web-container/cua-driver-mcp
COPY scripts/sync-playwright-token.mjs /usr/local/libexec/pi-web-container/sync-playwright-token.mjs
COPY supervisord.conf /etc/supervisord.conf
COPY seed/ /usr/share/pi-web-container/seed/
RUN chmod 755 /usr/local/bin/pi-web-entrypoint \
              /usr/local/libexec/pi-web-container/service \
              /usr/local/libexec/pi-web-container/chromium-wrapper \
              /usr/local/libexec/pi-web-container/dock-autohide.mjs \
              /usr/local/libexec/pi-web-container/cua-driver-mcp \
              /usr/local/libexec/pi-web-container/sync-playwright-token.mjs \
 && mkdir -p /etc/chromium/policies/managed \
 && printf '%s\n' \
      '{' \
      '  "ExtensionInstallForcelist": [' \
      '    "mmlmfjhmonkocbjadbfplnigmagldckm;https://clients2.google.com/service/update2/crx"' \
      '  ]' \
      '}' > /etc/chromium/policies/managed/playwright-extension.json

WORKDIR /home
CMD ["/usr/local/bin/pi-web-entrypoint"]
