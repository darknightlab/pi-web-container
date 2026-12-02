#!/usr/bin/env node
// Sync PLAYWRIGHT_MCP_EXTENSION_TOKEN into Chromium's Local Storage LevelDB
// for the Playwright Extension (mmlmfjhmonkocbjadbfplnigmagldckm) before
// Chromium starts, so --extension connects without an approval dialog.
import { mkdirSync } from 'node:fs';
import { createRequire } from 'node:module';

const [dbPath, token] = process.argv.slice(2);
if (!dbPath || !token) {
  console.error('Usage: sync-playwright-token.mjs <leveldb-dir> <token>');
  process.exit(1);
}

mkdirSync(dbPath, { recursive: true });
const require = createRequire('/usr/local/lib/pi-web-container/runtime/package.json');
const { ClassicLevel } = require('classic-level');

const EXTENSION_ID = 'mmlmfjhmonkocbjadbfplnigmagldckm';
const key = Buffer.from(`_chrome-extension://${EXTENSION_ID}\x00\x01auth-token`, 'utf8');
const expected = Buffer.from(`\x01${token}`, 'utf8');

const db = new ClassicLevel(dbPath, { keyEncoding: 'buffer', valueEncoding: 'buffer' });
try {
  let current;
  try {
    current = await db.get(key);
  } catch (err) {
    if (err?.code !== 'LEVEL_NOT_FOUND') throw err;
  }
  if (!current || !current.equals(expected)) {
    await db.put(key, expected);
  }
} finally {
  await db.close();
}
