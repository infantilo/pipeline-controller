'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs'), os = require('os'), path = require('path');
const { parseDeviceMonitor, normalizeDecklinkSrc, isDecklinkMode, createScanner } = require('../lib/DeckLinkDetect');
const DeckLinkProbe = require('../lib/DeckLinkProbe');

const block = (klass, extra = '', name = 'DeckLink Duo 2') => `Device found:
\tname  : ${name}
\tclass : ${klass}
\tcaps  : video/x-raw, format=UYVY, width=1920, height=1080, framerate=25/1
\tproperties:
\t\tfoo = 1
\tgst-launch-1.0 decklinkvideosrc ${extra} ! ...
`;

test('duplex card yields input and output', () => {
  const d = parseDeviceMonitor(block('Video/Source/Hardware') + block('Video/Sink/Hardware'));
  assert.deepStrictEqual(d.map(x => `${x.device}:${x.dir}`), ['0:in', '0:out']);
  assert.deepStrictEqual(d[0].formats, ['1920x1080@25']);
});

test('reported device numbers win, fallback counts per direction', () => {
  const d = parseDeviceMonitor(['', 'device-number=1', 'device-number=2', 'device-number=3']
    .map(n => block('Video/Source', n)).join('') + block('Video/Sink'));
  assert.deepStrictEqual(d.map(x => `${x.device}:${x.dir}`), ['0:in', '0:out', '1:in', '2:in', '3:in']);
});

test('foreign devices and empty output are ignored', () => {
  assert.deepStrictEqual(parseDeviceMonitor('Device found:\n\tname  : Webcam\n\tclass : Video/Source\n'), []);
  assert.deepStrictEqual(parseDeviceMonitor(''), []);
});

test('video-format=<mode> is removed, pixel formats stay', () => {
  assert.strictEqual(normalizeDecklinkSrc('decklinkvideosrc device-number=1 video-format=1080p25'), 'decklinkvideosrc device-number=1');
  assert.strictEqual(normalizeDecklinkSrc('decklinkvideosrc video-format=8bit-yuv'), 'decklinkvideosrc video-format=8bit-yuv');
  assert.ok(isDecklinkMode('1080i50') && isDecklinkMode('2160p2997') && !isDecklinkMode('bogus; rm'));
});

test('scanner reports missing tool, keeps last inventory on failure', async () => {
  assert.strictEqual((await createScanner({ cmd: '/nonexistent/tool' }).scan()).status, 'tool-missing');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dl-'));
  const tool = path.join(dir, 'mon');
  fs.writeFileSync(tool, `#!/bin/sh\n[ -f ${dir}/fail ] && exit 1\ncat <<'X'\n${block('Video/Source')}X\n`, { mode: 0o755 });
  const s = createScanner({ cmd: tool });
  assert.strictEqual((await s.scan()).status, 'ok');
  fs.writeFileSync(path.join(dir, 'fail'), '');
  const r = await s.scan({ force: true });
  assert.strictEqual(r.status, 'error');
  assert.strictEqual(r.devices.length, 1);
  fs.rmSync(dir, { recursive: true, force: true });
});

test('sink open test sets mode and matching caps', () => {
  const a = DeckLinkProbe._sinkTestArgs(2, '1080i50').join(' ');
  assert.match(a, /mode=1080i50/);
  assert.match(a, /interlace-mode=interleaved/);
  assert.match(DeckLinkProbe._sinkTestArgs(0).join(' '), /mode=1080p25/);
});
