(() => {
  if (!['/g2/', '/g2/auctions.html'].includes(location.pathname)) return;
  const hostId = 'cotabby-copart-monitor';
  if (document.getElementById(hostId)) return;
  const { readLiveLots, newRecord, observe, closeRecord } = globalThis.CopartCapture;
  const currency = new Intl.NumberFormat('de-DE', { style: 'currency', currency: 'EUR' });
  const clock = new Intl.DateTimeFormat('de-DE', { timeStyle: 'medium' });
  const price = cents => cents == null ? '—' : currency.format(cents / 100);
  const at = instant => instant ? ' um ' + clock.format(new Date(instant)) : '';
  const lanes = new Map();
  let visibleLanes = new Set();
  const pending = new Map();
  let recentlyClosed;
  let writing = false;
  let scheduled = false;
  let lastRender = '';
  let syncState = 'Caria-Synchronisierung wartet';

  const host = document.createElement('div');
  host.id = hostId;
  const root = host.attachShadow({ mode: 'open' });
  root.innerHTML = `
    <style>
      :host { position: fixed; right: 12px; bottom: 12px; z-index: 9999;
        font: 13px/1.45 system-ui, sans-serif; color: #202b34; }
      * { box-sizing: border-box; }
      [hidden] { display: none !important; }
      button { font: inherit; cursor: pointer; color: white; background: #234f74; border: 0;
        border-radius: 4px; padding: 6px 9px; font-weight: 600; }
      button:focus-visible { outline: 2px solid #176697; outline-offset: 2px; }
      #toggle { display: block; margin: 6px 0 0 auto; }
      section { width: min(390px, calc(100vw - 24px)); max-height: min(480px, calc(100vh - 60px));
        overflow: auto; border: 1px solid #b8c5cf; border-radius: 6px; background: white;
        box-shadow: 0 3px 14px rgb(21 34 46 / 20%); padding: 12px; }
      h2,p { margin: 0; }
      h2 { font-size: 15px; }
      ul { padding: 0; margin: 6px 0 0; list-style: none; }
      li { border-top: 1px solid #e1e7eb; padding: 6px 0; }
      #sync { margin-top: 6px; color: #4a5b67; }
      li span { display: block; }
      li strong { overflow-wrap: anywhere; }
    </style>
    <section id="panel" aria-labelledby="heading" hidden>
      <h2 id="heading">Auktionsmonitor</h2>
      <p id="empty">Keine laufenden Lose in geöffneten Auktionsfenstern.</p>
      <ul id="lots" aria-label="Beobachtete Lose"></ul>
      <p id="sync" role="status"></p>
    </section>
    <button id="toggle" type="button" aria-expanded="false" aria-controls="panel">Auktionsmonitor</button>
  `;
  document.body.append(host);

  const get = id => root.getElementById(id);
  const panel = get('panel');
  const toggle = get('toggle');

  function render() {
    if (get('sync').textContent !== syncState) get('sync').textContent = syncState;
    if (panel.hidden) return;
    const shown = [...visibleLanes].map(lane => lanes.get(lane).record)
      .filter(record => record !== recentlyClosed);
    if (recentlyClosed) shown.push(recentlyClosed);
    const signature = JSON.stringify(shown.map(record => [record.id, record.revision]));
    if (signature === lastRender) return;
    lastRender = signature;
    get('empty').hidden = shown.length > 0;
    get('lots').replaceChildren(...shown.map(record => {
      const row = document.createElement('li');
      const heading = document.createElement('strong');
      heading.textContent = ['Los ' + record.lot, record.title].filter(Boolean).join(' · ');
      const counts = document.createElement('span');
      counts.textContent = record.bids.length + ' beobachtete Gebote · Erstes ' +
        price(record.bids[0]?.cents) + ' · Letztes ' + price(record.bids.at(-1)?.cents);
      const timing = document.createElement('span');
      timing.textContent = record.firstBidAt
        ? 'Erste Erfassung' + at(record.firstBidAt) + ' · Letzte Erfassung' + at(record.lastBidAt)
        : '';
      const status = document.createElement('span');
      const vat = record.vat === null ? 'MwSt.-Status unbekannt' : record.vat ? 'zzgl. MwSt.' : 'nicht zzgl. MwSt.';
      status.textContent = [vat, record.reserveLabel, record.outcomeLabel ||
        (record.closedAt ? 'Los beendet · Ergebnis unbekannt' : 'Live')].filter(Boolean).join(' · ');
      const lastBidder = record.bids.at(-1)?.bidder;
      const lastReserveChange = record.reserveChanges.findLast(change => change.from && change.to === 'no_reserve');
      row.append(heading, counts);
      if (timing.textContent) row.append(timing);
      row.append(status);
      if (lastBidder || lastReserveChange) {
        const detail = document.createElement('span');
        detail.textContent = [lastBidder, lastReserveChange && 'Kein Mindestpreis bei ' + price(lastReserveChange.priceCents)]
          .filter(Boolean).join(' · ');
        row.append(detail);
      }
      return row;
    }));
  }

  function queue(record, now) {
    record.revision++;
    record.updatedAt = now;
    pending.set(record.id, structuredClone(record));
  }

  async function write() {
    if (writing || !pending.size) return;
    writing = true;
    const batch = [...pending.values()];
    try {
      await chrome.storage.local.set(Object.fromEntries(batch.map(record =>
        ['copart:' + record.id + ':' + record.revision, record])));
      for (const record of batch) {
        if (pending.get(record.id)?.revision === record.revision) pending.delete(record.id);
      }
      writing = false;
      if (pending.size) void write();
    } catch {
      syncState = 'Beobachtungen konnten nicht in Opera gespeichert werden';
      render();
      writing = false;
    }
  }

  function sample() {
    const now = new Date().toISOString();
    const lots = readLiveLots(document);
    visibleLanes = new Set(lots.map(lot => lot.lane));
    for (const lot of lots) {
      let lane = lanes.get(lot.lane);
      if (lane?.record.lot !== lot.number) {
        if (lane) {
          if (!lane.record.closedAt) {
            closeRecord(lane.record, now);
            queue(lane.record, now);
          }
          recentlyClosed = lane.record;
        }
        lane = { record: newRecord(lot, now) };
        lanes.set(lot.lane, lane);
      }
      if (observe(lane.record, lot, now) || lane.record.revision === 0) queue(lane.record, now);
    }
    if (lanes.size && lots.length === 0 &&
        [...document.querySelectorAll('td > div')].some(node =>
          node.textContent.trim() === 'Keine Live Auktionen' && node.getClientRects().length)) {
      for (const { record } of lanes.values()) {
        if (!record.closedAt) {
          closeRecord(record, now);
          queue(record, now);
        }
        recentlyClosed = record;
      }
      lanes.clear();
    }
    void write();
    render();
  }

  toggle.addEventListener('click', () => {
    panel.hidden = !panel.hidden;
    toggle.setAttribute('aria-expanded', String(!panel.hidden));
    render();
  });

  chrome.storage.onChanged.addListener((changes, area) => {
    if (area !== 'local' || !changes.copartSyncState) return;
    syncState = changes.copartSyncState.newValue ?? syncState;
    render();
  });
  chrome.storage.local.get('copartSyncState').then(values => {
    syncState = values.copartSyncState ?? syncState;
    render();
  }).catch(() => {});

  // Keep the site in control of joining lanes and bidding. All auction activity
  // is read from the DOM the tab already receives, including in the background.
  new MutationObserver(() => {
    if (scheduled) return;
    scheduled = true;
    setTimeout(() => {
      scheduled = false;
      sample();
    }, 120);
  }).observe(document.body, {
    childList: true, subtree: true, characterData: true, attributes: true,
    attributeFilter: ['class', 'hidden', 'style'],
  });
  sample();
})();
