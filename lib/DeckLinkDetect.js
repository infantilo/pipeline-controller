'use strict';
/**
 * DeckLink-Kartenerkennung (Vorbild: omp-capture-card/detect.rs).
 *
 * gst-kit hat keine Device-Provider-API, deshalb wird die Ausgabe von
 * gst-device-monitor-1.0 geparst — rein und testbar. Der Scan läuft asynchron
 * (blockiert den Event-Loop nie, auch nicht on-air), ist Single-Flight,
 * gecacht und behält bei Fehlern das letzte gute Ergebnis.
 */
const { execFile } = require('child_process');

const PIXEL_FORMATS = new Set(['auto', '8bit-yuv', '10bit-yuv', '8bit-argb', '8bit-bgra', '10bit-rgb']);
const MODE_RE = /^(auto|ntsc|ntsc2398|ntsc-p|pal|pal-p|ntsc-widescreen|ntsc2398-widescreen|pal-widescreen|ntsc-p-widescreen|pal-p-widescreen|(720|1080|1556|2160|4320)[ip]\d{2,5}|(2kdcp|2kdci|2k|4kdci|8kdci)[0-9a-z]*)$/i;

function isDecklinkMode(v) { return MODE_RE.test(String(v || '')); }

/**
 * Entfernt das irrtümlich als Modus gesetzte video-format= (das ist das
 * PIXELformat — ein Mode-Nick dort verhindert den Start der Pipeline).
 * Echte Pixelformate bleiben erhalten.
 */
function normalizeDecklinkSrc(src) {
  if (!src || !/decklinkvideo(src|sink)/i.test(src)) return src;
  return src.replace(/\s+video-format=("?)([\w-]+)\1/g,
    (m, _q, v) => (!PIXEL_FORMATS.has(v.toLowerCase()) && isDecklinkMode(v)) ? '' : m);
}

/** 'WxH@fps' aus den Caps-Zeilen eines Geräteblocks. */
function _parseFormats(block) {
  const m = block.match(/caps\s*:([\s\S]*?)(?:properties:|gst-launch|$)/);
  if (!m) return [];
  const out = new Set();
  for (const line of m[1].split('\n')) {
    const w  = line.match(/\bwidth=(?:\(int\))?(\d+)/);
    const h  = line.match(/\bheight=(?:\(int\))?(\d+)/);
    const fr = line.match(/\bframerate=(?:\(fraction\))?(\d+)\/(\d+)/);
    if (!w || !h || !fr) continue;
    const fps = Math.round(+fr[1] / +fr[2]);
    if (fps > 0) out.add(`${w[1]}x${h[1]}@${fps}`);
  }
  return [...out];
}

/**
 * Rein: Ausgabe von gst-device-monitor-1.0 → DeckLink-Anschlüsse.
 * @returns {{device:number, dir:'in'|'out', media:'video'|'audio', name:string, maxChannels:number|null, formats:string[]}[]}
 */
function parseDeviceMonitor(text) {
  const counters = {};
  const out = new Map();
  for (const block of String(text || '').split(/(?=Device found:)/)) {
    const name  = block.match(/name\s*:\s*(.+)/)?.[1]?.trim() || '';
    const klass = block.match(/class\s*:\s*(.+)/)?.[1]?.trim() || '';
    if (!/decklink|blackmagic/i.test(name) && !/decklink(video|audio)(src|sink)/.test(block)) continue;
    const media = klass.startsWith('Video/') ? 'video' : klass.startsWith('Audio/') ? 'audio' : null;
    const dir   = /\/Sink/.test(klass) ? 'out' : /\/Source/.test(klass) ? 'in' : null;
    if (!media || !dir) continue;
    // Laufnummer je Richtung UND Medium, falls das Plugin keine Nummer meldet.
    const key = `${media}/${dir}`;
    const idx = counters[key] || 0;
    counters[key] = idx + 1;
    const num = block.match(/device[.\-](?:number|path)\s*[=:]\s*(?:\(\w+\))?(\d+)/i);
    const device = num ? +num[1] : idx;
    const chans = [...block.matchAll(/channels=(?:\(int\))?(\d+)/g)].map(c => +c[1]);
    const entry = {
      device, dir, media, name,
      maxChannels: media === 'audio' && chans.length ? Math.max(...chans) : null,
      formats: media === 'video' ? _parseFormats(block) : [],
    };
    out.set(`${device}/${key}`, entry);
  }
  return [...out.values()].sort((a, b) => a.device - b.device || a.dir.localeCompare(b.dir) || a.media.localeCompare(b.media));
}

/** decklinkaudiosrc "channels" ist ein festes Enum {2, 8, 16}. */
function audioChannelEnum(n) { return n >= 16 ? 16 : n >= 8 ? 8 : 2; }

function createScanner({ cmd = 'gst-device-monitor-1.0', timeoutMs = 8000, ttlMs = 15000 } = {}) {
  let last = { status: 'none', note: null, devices: [], ts: 0 };
  let inflight = null;

  const run = () => new Promise(resolve => {
    execFile(cmd, [], { timeout: timeoutMs, maxBuffer: 4 * 1024 * 1024 }, (err, stdout) => {
      if (err) {
        const status = err.code === 'ENOENT' ? 'tool-missing' : err.killed ? 'timeout' : 'error';
        const why = status === 'tool-missing' ? `${cmd} ist nicht installiert`
          : status === 'timeout' ? `Gerätesuche hat nach ${timeoutMs / 1000}s nicht geantwortet`
          : `Gerätesuche fehlgeschlagen: ${String(err.message).split('\n')[0].slice(0, 200)}`;
        // Letztes gutes Inventar behalten — ein Scan-Fehler heißt nicht "keine Karte".
        return resolve({ status, note: why, devices: last.devices, ts: Date.now() });
      }
      const devices = parseDeviceMonitor(stdout);
      resolve({ status: devices.length ? 'ok' : 'none', note: devices.length ? null : 'Keine DeckLink-Karte gefunden', devices, ts: Date.now() });
    });
  });

  return {
    scan({ force = false } = {}) {
      if (inflight) return inflight;
      if (!force && last.ts && Date.now() - last.ts < ttlMs) return Promise.resolve(last);
      inflight = run().then(r => (last = r)).finally(() => { inflight = null; });
      return inflight;
    },
  };
}

module.exports = { parseDeviceMonitor, normalizeDecklinkSrc, isDecklinkMode, audioChannelEnum, createScanner };
