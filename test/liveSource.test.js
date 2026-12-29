'use strict';
const test = require('node:test');
const assert = require('node:assert');
const MasterPipeline = require('../lib/MasterPipeline');

const liveSources = [{ id: 'live1', gstSrc: 'decklinkvideosrc device-number=0', keepAlive: true }];

test('availability, broken/clear resets signal cache', () => {
  const m = new MasterPipeline({ liveSources });
  assert.strictEqual(m.getLiveAvailability('live1'), 'unknown');
  m._liveSignalCache.live1 = true;
  assert.strictEqual(m.getLiveAvailability('live1'), 'ok');
  m.markLiveSourceBroken('live1', 'x');
  assert.strictEqual(m.getLiveAvailability('live1'), 'broken');
  m.clearLiveSourceBroken('live1');
  assert.strictEqual(m.getLiveAvailability('live1'), 'unknown');
});

test('only sources that fail to open are isolated, without extra rebuild', async () => {
  const m = new MasterPipeline({ liveSources: [...liveSources, { id: 'live2', gstSrc: 'decklinkvideosrc device-number=1', keepAlive: true }] });
  const events = [];
  m.on('live-source-broken', d => events.push(d));
  const marked = await m.isolateUnopenableSources(async dn => ({ status: dn === 1 ? 'open-failed' : 'ok' }));
  assert.deepStrictEqual(marked, ['live2']);
  assert.strictEqual(events[0].rebuild, false);
});

test('legacy video-format mode is not passed to the pipeline', () => {
  const m = new MasterPipeline({ liveSources: [{ ...liveSources[0], gstSrc: 'decklinkvideosrc device-number=0 video-format=1080p25', videoFormat: '1080p25' }] });
  m.build();
  assert.doesNotMatch(m._pipeStr, /video-format=1080p25/);
  assert.match(m._pipeStr, /mode=1080p25/);
});

const PlaylistEngine = require('../lib/PlaylistEngine');

test('playlist treats broken/no-signal like a missing file and halts after N', async () => {
  for (const [state, blocked] of [['ok', false], ['unknown', false], ['no-signal', true], ['broken', true]]) {
    const pl = new PlaylistEngine({ getLiveAvailability: () => state }, {}, {}, { liveSources: [], missingBehavior: 'skip', maxConsecutiveMissing: 2 });
    pl.setLiveSources(liveSources);
    let advanced = 0, halted = 0;
    pl._advance = () => advanced++;
    pl.stop = async () => {};
    pl.on('missing-media-halt', () => halted++);
    const ev = { id: 'e', source: 'live1' };
    assert.strictEqual(await pl._handleInvalidLiveSignal('live1', ev, 'cut', 'fast', null, 25), blocked);
    await pl._handleInvalidLiveSignal('live1', ev, 'cut', 'fast', null, 25);
    assert.strictEqual(advanced, blocked ? 1 : 0);
    assert.strictEqual(halted, blocked ? 1 : 0);
  }
});
