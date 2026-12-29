'use strict';
/**
 * Serialisiert Start/Stop/Restart der Master-Pipeline.
 *
 * Start und Stop dürfen nie überlappen (doppelter DeckLink-Open, halb aufgebaute
 * Pipeline). "wanted" hält den Bedienerwillen fest: ein manueller Stop bricht
 * laufende Wiederversuche ab, und automatische Restarts (Heal, Watchdog) wecken
 * einen bewusst gestoppten Master nicht wieder auf.
 */
class MasterLifecycle {
  /**
   * @param {{start:(isAborted:()=>boolean)=>Promise<boolean>, stop:()=>Promise<void>,
   *          isRunning:()=>boolean, log?:(msg:string, level?:string)=>void,
   *          autoRetry?:boolean, backoffMs?:number[]}} o
   */
  constructor({ start, stop, isRunning, log = () => {}, autoRetry = true, backoffMs = [30000, 60000, 120000, 300000] }) {
    this._startImpl = start;
    this._stopImpl  = stop;
    this._isRunning = isRunning;
    this._log       = log;
    this._autoRetry = autoRetry;
    this._backoff   = backoffMs;
    this.started    = false;
    this.wanted     = false;
    this._busy      = 0;
    this._tail      = Promise.resolve();
    this._pending   = null;   // geteiltes Ergebnis paralleler ensure()-Aufrufe
    this._retry     = null;
    this._failures  = 0;
  }

  get busy() { return this._busy > 0; }

  _enqueue(job) {
    this._busy++;
    const run = this._tail.then(job).finally(() => { this._busy--; });
    this._tail = run.catch(() => {});
    return run;
  }

  _clearRetry() {
    if (this._retry) { clearTimeout(this._retry); this._retry = null; }
  }

  async _doStart() {
    if (this.started && this._isRunning()) return true;
    this.started = false;
    if (!this.wanted) return false;
    let ok = false;
    try { ok = await this._startImpl(() => !this.wanted); }
    catch (e) { this._log(`Master-Start: ${e.message}`, 'error'); }
    if (ok && this.wanted) {
      this.started = true;
      this._failures = 0;
      this._clearRetry();
    } else if (!ok) {
      this._scheduleRetry();
    }
    return ok;
  }

  _scheduleRetry() {
    if (!this._autoRetry || !this.wanted || this._retry) return;
    const delay = this._backoff[Math.min(this._failures, this._backoff.length - 1)];
    this._failures++;
    this._log(`Master-Start fehlgeschlagen — nächster automatischer Versuch in ${Math.round(delay / 1000)}s`, 'warn');
    this._retry = setTimeout(() => {
      this._retry = null;
      if (this.wanted && !this.started) this.ensure().catch(() => {});
    }, delay);
    this._retry.unref?.();
  }

  /** Start anfordern (Bedienerwille: Master soll laufen). */
  ensure() {
    this.wanted = true;
    if (!this._pending) {
      const p = this._enqueue(() => this._doStart());
      this._pending = p;
      p.finally(() => { if (this._pending === p) this._pending = null; }).catch(() => {});
    }
    return this._pending;
  }

  /** Bewusster Stop — gewinnt gegen laufende Starts und geplante Wiederversuche. */
  stop() {
    this.wanted = false;
    this._pending = null;
    this._failures = 0;
    this._clearRetry();
    return this._enqueue(async () => {
      this.started = false;
      await this._stopImpl();
    });
  }

  /**
   * Stop + (Pause) + Start als ein unteilbarer Schritt.
   * @param {{auto?:boolean, settleMs?:number}} o  auto=true respektiert einen manuellen Stop
   */
  restart({ auto = false, settleMs = 0 } = {}) {
    if (auto && !this.wanted) return Promise.resolve(false);
    this.wanted = true;
    this._pending = null;
    this._clearRetry();
    return this._enqueue(async () => {
      if (!this.wanted) return false;
      this.started = false;
      await this._stopImpl();
      if (settleMs) await new Promise(r => setTimeout(r, settleMs));
      return this._doStart();
    });
  }

  /** Vom Watchdog: Pipeline unerwartet stehengeblieben? */
  async watchdog() {
    if (!this.wanted || !this.started || this.busy || this._isRunning()) return false;
    this._log('⚠ Master-Pipeline nicht aktiv — Auto-Restart', 'warn');
    return this.restart({ auto: true });
  }
}

module.exports = MasterLifecycle;
