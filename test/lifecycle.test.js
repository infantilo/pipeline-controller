'use strict';
const test = require('node:test');
const assert = require('node:assert');
const MasterLifecycle = require('../lib/MasterLifecycle');

function setup({ results = [], ...opts } = {}) {
  const state = { running: false, active: 0, maxActive: 0, starts: 0 };
  const wait = async () => {
    state.active++; state.maxActive = Math.max(state.maxActive, state.active);
    await new Promise(r => setTimeout(r, 5)); state.active--;
  };
  const lc = new MasterLifecycle({
    start: async () => { await wait(); const ok = results.length ? results.shift() : true; state.starts++; state.running = ok; return ok; },
    stop: async () => { await wait(); state.running = false; },
    isRunning: () => state.running,
    ...opts,
  });
  return { lc, state };
}

test('parallel ensure() starts once, nothing overlaps', async () => {
  const { lc, state } = setup();
  await Promise.all([lc.ensure(), lc.ensure(), lc.restart(), lc.ensure()]);
  assert.strictEqual(state.maxActive, 1);
  assert.strictEqual(state.starts, 2);
  assert.ok(lc.started && state.running);
});

test('manual stop wins; automatic restart does not revive', async () => {
  const { lc, state } = setup();
  const a = lc.ensure();
  await Promise.all([a, lc.stop()]);
  assert.strictEqual(state.running, false);
  assert.strictEqual(await lc.restart({ auto: true }), false);
  assert.strictEqual(state.running, false);
});

test('failed start is retried with backoff until stop', async () => {
  const { lc, state } = setup({ results: [false, false], backoffMs: [10] });
  assert.strictEqual(await lc.ensure(), false);
  await new Promise(r => setTimeout(r, 80));
  assert.ok(lc.started);
  assert.strictEqual(state.starts, 3);
});

test('watchdog restarts a dead master', async () => {
  const { lc, state } = setup();
  await lc.ensure();
  state.running = false;
  assert.strictEqual(await lc.watchdog(), true);
  assert.strictEqual(state.starts, 2);
});
