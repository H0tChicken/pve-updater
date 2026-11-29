// Tests for HB_PROBE, the Homebridge decision script embedded in pve-update.sh.
// Runs anywhere with Node >= 22 (no root, no Proxmox):  node --test tests/hb-probe.test.mjs
// Each case builds a fake storage dir (package.json + node_modules/*/package.json)
// and a fake registry, runs the probe exactly as extracted from the script, and
// checks its pkg|... lines.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const script = fs.readFileSync(path.join(here, '..', 'pve-update.sh'), 'utf8');
const m = script.match(/^HB_PROBE=\$\(cat <<'JS'\n([\s\S]*?)\nJS\n\)$/m);
const PROBE = m ? m[1] : null;
const NPM = path.join(here, 'fakes-hb', 'npm');
const SEMVER = path.join(execFileSync('npm', ['root', '-g'], { encoding: 'utf8' }).trim(), 'npm', 'node_modules', 'semver');

// deps: { name: spec }, installed: { name: version }, registry: { name: {version, engines} | "fail" }
function probe({ deps, installed = {}, registry = {}, envPath = process.env.PATH }) {
  assert.ok(PROBE, "HB_PROBE=$(cat <<'JS' ... JS) not found in pve-update.sh");
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'hbp-'));
  fs.writeFileSync(path.join(dir, 'package.json'), JSON.stringify({ dependencies: deps }));
  for (const [name, version] of Object.entries(installed)) {
    const d = path.join(dir, 'node_modules', name);
    fs.mkdirSync(d, { recursive: true });
    fs.writeFileSync(path.join(d, 'package.json'), JSON.stringify({ name, version }));
  }
  fs.writeFileSync(path.join(dir, 'registry.json'), JSON.stringify(registry));
  const calls = path.join(dir, 'calls.txt');
  fs.writeFileSync(calls, '');
  const r = spawnSync(process.execPath, ['-e', PROBE], {
    encoding: 'utf8',
    env: { PATH: envPath, HB_DIR: dir, HB_NPM: NPM, HB_SEMVER: SEMVER, HB_NODE_VERSION: 'v26.13.1',
           HB_FAKE_REGISTRY: path.join(dir, 'registry.json'), HB_FAKE_CALLS: calls },
  });
  const out = { status: r.status, stderr: r.stderr, lines: r.stdout.split('\n').filter(Boolean), calls: fs.readFileSync(calls, 'utf8') };
  fs.rmSync(dir, { recursive: true, force: true });
  return out;
}
const line = (out, name) => out.lines.find((l) => l.startsWith(`pkg|${name}|`));

test('core patch release is an update', () => {
  const o = probe({ deps: { homebridge: '^2.5.0' }, installed: { homebridge: '2.5.0' }, registry: { homebridge: { version: '2.5.1' } } });
  assert.equal(line(o, 'homebridge'), 'pkg|homebridge|2.5.0|2.5.1|update|');
});

test('core major is held, and plugins are judged against the core that stays', () => {
  const o = probe({
    deps: { homebridge: '^2.5.1', 'homebridge-x': '1.0.0' },
    installed: { homebridge: '2.5.1', 'homebridge-x': '1.0.0' },
    registry: { homebridge: { version: '3.0.0' }, 'homebridge-x': { version: '2.0.0', engines: { homebridge: '^3.0.0' } } },
  });
  assert.equal(line(o, 'homebridge'), 'pkg|homebridge|2.5.1|3.0.0|held|new major 3.0.0 — update Homebridge by hand');
  assert.equal(line(o, 'homebridge-x'), 'pkg|homebridge-x|1.0.0|2.0.0|held|2.0.0 needs Homebridge ^3.0.0');
});

test('plugin minor installs even when its engines would not match', () => {
  const o = probe({
    deps: { homebridge: '^2.5.1', 'homebridge-x': '1.0.0' },
    installed: { homebridge: '2.5.1', 'homebridge-x': '1.0.0' },
    registry: { homebridge: { version: '2.5.1' }, 'homebridge-x': { version: '1.1.0', engines: { node: '^24' } } },
  });
  assert.equal(line(o, 'homebridge-x'), 'pkg|homebridge-x|1.0.0|1.1.0|update|');
});

test('plugin major with satisfied engines is an update', () => {
  const o = probe({
    deps: { homebridge: '^2.5.1', 'homebridge-x': '1.0.0' },
    installed: { homebridge: '2.5.1', 'homebridge-x': '1.0.0' },
    registry: { homebridge: { version: '2.5.1' }, 'homebridge-x': { version: '2.0.0', engines: { homebridge: '^2.0.0', node: '^22 || ^24 || ^26' } } },
  });
  assert.equal(line(o, 'homebridge-x'), 'pkg|homebridge-x|1.0.0|2.0.0|update|');
});

test('plugin major without engines is an update (npm prints a bare version)', () => {
  const o = probe({
    deps: { homebridge: '^2.5.1', 'homebridge-x': '1.0.0' },
    installed: { homebridge: '2.5.1', 'homebridge-x': '1.0.0' },
    registry: { homebridge: { version: '2.5.1' }, 'homebridge-x': { version: '2.0.0' } },
  });
  assert.equal(line(o, 'homebridge-x'), 'pkg|homebridge-x|1.0.0|2.0.0|update|');
});

test('plugin major needing the core this run installs is an update', () => {
  const o = probe({
    deps: { homebridge: '^2.5.1', 'homebridge-x': '1.0.0' },
    installed: { homebridge: '2.5.1', 'homebridge-x': '1.0.0' },
    registry: { homebridge: { version: '2.6.0' }, 'homebridge-x': { version: '2.0.0', engines: { homebridge: '^2.6.0' } } },
  });
  assert.equal(line(o, 'homebridge'), 'pkg|homebridge|2.5.1|2.6.0|update|');
  assert.equal(line(o, 'homebridge-x'), 'pkg|homebridge-x|1.0.0|2.0.0|update|');
});

test('plugin major needing another Node is held', () => {
  const o = probe({
    deps: { homebridge: '^2.5.1', 'homebridge-x': '1.0.0' },
    installed: { homebridge: '2.5.1', 'homebridge-x': '1.0.0' },
    registry: { homebridge: { version: '2.5.1' }, 'homebridge-x': { version: '2.0.0', engines: { node: '^24' } } },
  });
  assert.equal(line(o, 'homebridge-x'), 'pkg|homebridge-x|1.0.0|2.0.0|held|2.0.0 needs Node ^24');
});

test('a file: dependency is a local build and npm is never asked about it', () => {
  const o = probe({
    deps: { homebridge: '^2.5.1', '@xenuiswatching/homebridge-hubspace': 'file:local-plugins/xenuiswatching-homebridge-hubspace-2.3.3.tgz' },
    installed: { homebridge: '2.5.1', '@xenuiswatching/homebridge-hubspace': '2.3.3' },
    registry: { homebridge: { version: '2.5.1' }, '@xenuiswatching/homebridge-hubspace': { version: '9.9.9' } },
  });
  assert.equal(line(o, '@xenuiswatching/homebridge-hubspace'), 'pkg|@xenuiswatching/homebridge-hubspace|2.3.3||local|installed from file — not updated');
  assert.doesNotMatch(o.calls, /hubspace/);
});

test('git, user/repo and dist-tag specs are local builds', () => {
  const o = probe({
    deps: { homebridge: '^2.5.1', 'hb-git': 'git+https://github.com/u/r.git', 'hb-gh': 'u/r', 'hb-tag': 'latest', 'hb-url': 'https://example.com/x.tgz' },
    installed: { homebridge: '2.5.1', 'hb-git': '1.0.0', 'hb-gh': '1.0.0', 'hb-tag': '1.0.0', 'hb-url': '1.0.0' },
    registry: { homebridge: { version: '2.5.1' } },
  });
  assert.equal(line(o, 'hb-git'), 'pkg|hb-git|1.0.0||local|installed from git — not updated');
  assert.equal(line(o, 'hb-gh'), 'pkg|hb-gh|1.0.0||local|installed from git — not updated');
  assert.equal(line(o, 'hb-tag'), 'pkg|hb-tag|1.0.0||local|installed from tag — not updated');
  assert.equal(line(o, 'hb-url'), 'pkg|hb-url|1.0.0||local|installed from url — not updated');
  assert.doesNotMatch(o.calls, /hb-/);
});

test('a registry failure leaves that package unknown and the rest decided', () => {
  const o = probe({
    deps: { homebridge: '^2.5.0', 'homebridge-x': '1.0.0' },
    installed: { homebridge: '2.5.0', 'homebridge-x': '1.0.0' },
    registry: { homebridge: { version: '2.5.1' }, 'homebridge-x': 'fail' },
  });
  assert.equal(line(o, 'homebridge-x'), "pkg|homebridge-x|1.0.0||unknown|registry didn't answer");
  assert.equal(line(o, 'homebridge'), 'pkg|homebridge|2.5.0|2.5.1|update|');
});

test('a dependency that is not installed is unknown', () => {
  const o = probe({
    deps: { homebridge: '^2.5.1', 'homebridge-x': '1.0.0' },
    installed: { homebridge: '2.5.1' },
    registry: { homebridge: { version: '2.5.1' }, 'homebridge-x': { version: '1.0.0' } },
  });
  assert.equal(line(o, 'homebridge-x'), 'pkg|homebridge-x|||unknown|not installed');
});

test('a scoped plugin update is decided like any other', () => {
  const o = probe({
    deps: { homebridge: '^2.5.1', '@homebridge-plugins/homebridge-lutron': '3.2.3' },
    installed: { homebridge: '2.5.1', '@homebridge-plugins/homebridge-lutron': '3.2.3' },
    registry: { homebridge: { version: '2.5.1' }, '@homebridge-plugins/homebridge-lutron': { version: '3.2.4' } },
  });
  assert.equal(line(o, '@homebridge-plugins/homebridge-lutron'), 'pkg|@homebridge-plugins/homebridge-lutron|3.2.3|3.2.4|update|');
});

test('up to date is current; core comes first; output ends with #done', () => {
  const o = probe({
    deps: { 'homebridge-x': '1.0.0', homebridge: '^2.5.1' },
    installed: { homebridge: '2.5.1', 'homebridge-x': '1.0.0' },
    registry: { homebridge: { version: '2.5.1' }, 'homebridge-x': { version: '1.0.0' } },
  });
  assert.equal(o.status, 0, o.stderr);
  assert.deepEqual(o.lines, ['pkg|homebridge|2.5.1|2.5.1|current|', 'pkg|homebridge-x|1.0.0|1.0.0|current|', '#done']);
});

test('npm runs even when node is not on PATH (pct exec gives a minimal PATH)', () => {
  const o = probe({ deps: { homebridge: '^2.5.0' }, installed: { homebridge: '2.5.0' }, registry: { homebridge: { version: '2.5.1' } },
                    envPath: '/usr/sbin:/usr/bin:/sbin:/bin' });
  assert.equal(line(o, 'homebridge'), 'pkg|homebridge|2.5.0|2.5.1|update|');
});
