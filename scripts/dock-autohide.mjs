#!/usr/bin/env node
// Event-driven Wayland listener for zwlr_foreign_toplevel_manager_v1.
// Keeps Ironbar's "dock" visible on top when no window is maximized/fullscreen,
// hides it when any non-minimized window is maximized/fullscreen, and lets
// bottom-edge hover (SIGUSR1 enter / SIGUSR2 leave) temporarily reveal it.

import { execFile, execFileSync } from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import path from "node:path";

const BAR_NAME = process.argv[2] || "dock";
const PID_FILE = "/tmp/pi-web-container/dock-autohide.pid";
// Height of the strip at the bottom of the output that the dock occupies. A
// focused window whose bottom edge reaches it hides the dock.
const DOCK_ZONE = Number(process.env.DOCK_ZONE || 96);
const SWAY_POLL_MS = 400;
const STATE_MAXIMIZED = 0;
const STATE_MINIMIZED = 1;
const STATE_FULLSCREEN = 3;
const LEAVE_HIDE_DELAY_MS = 500;

const runtimeDir = process.env.XDG_RUNTIME_DIR;
const waylandDisplay = process.env.WAYLAND_DISPLAY || "wayland-0";
if (!runtimeDir) {
  console.error("[dock-autohide] XDG_RUNTIME_DIR is not set");
  process.exit(1);
}
const socketPath = path.isAbsolute(waylandDisplay)
  ? waylandDisplay
  : path.join(runtimeDir, waylandDisplay);

try {
  fs.mkdirSync(path.dirname(PID_FILE), { recursive: true });
  fs.writeFileSync(PID_FILE, `${process.pid}\n`, { mode: 0o600 });
} catch {}

function wlString(str) {
  const bytes = Buffer.from(`${str}\0`, "utf8");
  const paddedLen = (bytes.length + 3) & ~3;
  const buf = Buffer.alloc(4 + paddedLen);
  buf.writeUInt32LE(bytes.length, 0);
  bytes.copy(buf, 4);
  return buf;
}

function wlMessage(objectId, opcode, payload = Buffer.alloc(0)) {
  const size = 8 + payload.length;
  const header = Buffer.alloc(8);
  header.writeUInt32LE(objectId, 0);
  header.writeUInt32LE((size << 16) | (opcode & 0xffff), 4);
  return Buffer.concat([header, payload]);
}

function runIronbar(cmd) {
  execFile("ironbar", ["bar", BAR_NAME, cmd], (err) => {
    if (err && process.env.DEBUG_DOCK_AUTOHIDE) {
      console.error(`[dock-autohide] ironbar bar ${BAR_NAME} ${cmd} failed:`, err.message);
    }
  });
}

let currentHidden = false;
let initialized = false;
let hovering = false;
let hideTimer = null;
const toplevels = new Map();

// --- sway backend -----------------------------------------------------------
// sway exposes no "maximized" state for floating windows, and it sends no event
// when one is resized, so poll its IPC socket and compare the focused window's
// bottom edge with the dock strip. Only the focused window counts, the way
// GNOME's dash behaves.
function swaySocketPath() {
  if (process.env.SWAYSOCK) return process.env.SWAYSOCK;
  try {
    for (const entry of fs.readdirSync(runtimeDir)) {
      if (entry.startsWith("sway-ipc.") && entry.endsWith(".sock")) return path.join(runtimeDir, entry);
    }
  } catch {}
  return null;
}

const swaySock = swaySocketPath();
let swayCovers = false;

function readSwayTree() {
  try {
    const out = execFileSync("swaymsg", ["-t", "get_tree"], {
      env: { ...process.env, SWAYSOCK: swaySock },
      encoding: "utf8",
    });
    return JSON.parse(out);
  } catch {
    return null;
  }
}

function recomputeSwayCoverage() {
  const tree = readSwayTree();
  if (!tree) return false;
  const output = (tree.nodes || []).find((n) => n.type === "output" && n.name !== "__i3");
  if (!output) return false;
  const height = output.rect.height;
  let focused = null;
  (function walk(node) {
    if (node.app_id && node.focused) focused = node;
    (node.nodes || []).concat(node.floating_nodes || []).forEach(walk);
  })(output);
  if (!focused) return false;
  const rect = focused.rect || {};
  return (rect.y || 0) + (rect.height || 0) >= height - DOCK_ZONE;
}

function startSwayBackend() {
  console.log(`[dock-autohide] sway backend (${swaySock})`);
  setInterval(() => {
    const covers = recomputeSwayCoverage();
    if (covers === swayCovers) return;
    swayCovers = covers;
    syncDockVisibility();
  }, SWAY_POLL_MS);
  swayCovers = recomputeSwayCoverage();
  syncDockVisibility(true);
}

function hasMaximizedWindow() {
  if (swaySock) return swayCovers;
  for (const tl of toplevels.values()) {
    const minimized = tl.states.has(STATE_MINIMIZED);
    const maximizedOrFull = tl.states.has(STATE_MAXIMIZED) || tl.states.has(STATE_FULLSCREEN);
    if (!minimized && maximizedOrFull) return true;
  }
  return false;
}

function setHidden(hidden, force = false) {
  if (!force && initialized && hidden === currentHidden) return;
  initialized = true;
  currentHidden = hidden;
  runIronbar(hidden ? "hide" : "show");
}

function syncDockVisibility(force = false) {
  if (hideTimer) {
    clearTimeout(hideTimer);
    hideTimer = null;
  }
  const shouldHide = hasMaximizedWindow() && !hovering;
  setHidden(shouldHide, force);
}

// SIGUSR1: pointer entered bottom edge trigger or dock itself -> reveal & hold
process.on("SIGUSR1", () => {
  hovering = true;
  if (hideTimer) {
    clearTimeout(hideTimer);
    hideTimer = null;
  }
  setHidden(false);
});

// SIGUSR2: pointer left dock or trigger -> re-hide shortly if a window is maximized
process.on("SIGUSR2", () => {
  hovering = false;
  if (hideTimer) clearTimeout(hideTimer);
  if (hasMaximizedWindow()) {
    hideTimer = setTimeout(() => {
      hideTimer = null;
      if (!hovering && hasMaximizedWindow()) setHidden(true);
    }, LEAVE_HIDE_DELAY_MS);
  }
});

function connect() {
  const sock = net.createConnection(socketPath);
  let nextId = 2;
  const registryId = nextId++;
  let managerId = null;
  let rx = Buffer.alloc(0);

  sock.on("connect", () => {
    const p = Buffer.alloc(4);
    p.writeUInt32LE(registryId, 0);
    sock.write(wlMessage(1, 1, p));
    setTimeout(() => syncDockVisibility(true), 1200);
  });

  sock.on("data", (chunk) => {
    rx = Buffer.concat([rx, chunk]);
    while (rx.length >= 8) {
      const objId = rx.readUInt32LE(0);
      const word = rx.readUInt32LE(4);
      const size = word >>> 16;
      const opcode = word & 0xffff;
      if (size < 8 || rx.length < size) break;
      const payload = rx.subarray(8, size);
      rx = rx.subarray(size);

      if (objId === registryId && opcode === 0) {
        const name = payload.readUInt32LE(0);
        const strLen = payload.readUInt32LE(4);
        const iface = payload.subarray(8, 8 + Math.max(0, strLen - 1)).toString("utf8");
        const paddedStr = (strLen + 3) & ~3;
        const version = payload.readUInt32LE(8 + paddedStr);
        if (iface === "zwlr_foreign_toplevel_manager_v1" && managerId === null) {
          managerId = nextId++;
          const ifaceBuf = wlString(iface);
          const bindPayload = Buffer.alloc(4 + ifaceBuf.length + 8);
          bindPayload.writeUInt32LE(name, 0);
          ifaceBuf.copy(bindPayload, 4);
          bindPayload.writeUInt32LE(Math.min(version, 3), 4 + ifaceBuf.length);
          bindPayload.writeUInt32LE(managerId, 8 + ifaceBuf.length);
          sock.write(wlMessage(registryId, 0, bindPayload));
        }
      } else if (managerId !== null && objId === managerId && opcode === 0) {
        const handleId = payload.readUInt32LE(0);
        toplevels.set(handleId, { pendingStates: new Set(), states: new Set() });
      } else if (toplevels.has(objId)) {
        const tl = toplevels.get(objId);
        if (opcode === 4) {
          const byteLen = payload.readUInt32LE(0);
          const next = new Set();
          for (let off = 4; off + 4 <= 4 + byteLen && off + 4 <= payload.length; off += 4) {
            next.add(payload.readUInt32LE(off));
          }
          tl.pendingStates = next;
        } else if (opcode === 5) {
          tl.states = tl.pendingStates;
          syncDockVisibility();
        } else if (opcode === 6) {
          toplevels.delete(objId);
          sock.write(wlMessage(objId, 8));
          syncDockVisibility();
        }
      }
    }
  });

  sock.on("error", () => {});
  sock.on("close", () => {
    toplevels.clear();
    setTimeout(connect, 1000);
  });
}

if (swaySock) {
  startSwayBackend();
} else {
  connect();
}
