import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright-core';

const profile = await mkdtemp(tmpdir() + '/copart-monitor-');
const extension = fileURLToPath(new URL('../extension', import.meta.url));
const base = 'https://g2auction.copart.de/g2/';
let context;
try {
  const executablePath = process.env.COPART_BROWSER;
  context = await chromium.launchPersistentContext(profile, {
    ...(executablePath ? { executablePath } : { channel: 'chromium' }), headless: true,
    args: ['--disable-extensions-except=' + extension, '--load-extension=' + extension,
      '--host-resolver-rules=MAP suchen.mobile.de 127.0.0.1'],
  });
  const doc = `<!doctype html><html lang="de"><meta charset="utf-8"><body>
    <widget><lot-header><section id="lotDesc-COPARTDE01B">
      <a href="https://copart.de/lot/50740001">2021 Test car</a><div class="reserve">Unter Vorbehalt</div>
    </section></lot-header>
    <div id="lot-details-wrapper-COPARTDE01B"><label>Verkauf zzgl. MwSt.</label><div>Ja</div></div>
    <bidding-dialer-refactor><svg><text>€1.200</text><text>Bieten!</text><text>Tschechie...</text></svg></bidding-dialer-refactor>
    <bidding-previous-bids><div class="previousBidsDetails">
      <div class="prevBidStateName">Polen</div><div class="prevBidStateName">€1.100</div>
    </div></bidding-previous-bids>
    <form><button type="submit" class="btn-auctions">Bieten</button></form>
    <div class="megaFutureLotAreaWrapper"><div id="lotDesc-COPARTDE01B">
      <a href="https://copart.de/lot/50740002">Upcoming car</a></div></div></widget>
    <script>window.bidEvents=0; document.querySelector('form').addEventListener('submit', event => {
      event.preventDefault(); window.bidEvents++;
    });</script></body></html>`;
  await context.route('https://www.copart.de/auctionDashboard', route =>
    route.fulfill({ contentType: 'text/html', body: '<iframe width="850" height="530" src="' + base + '"></iframe>' }));
  await context.route(base, route => route.fulfill({ contentType: 'text/html', body: doc }));
  let dealerReady = false;
  let rejectedLot;
  const sent = [];
  await context.route('https://hebrosauto.caria.bg/**', route => {
    if (new URL(route.request().url()).pathname === '/admin/tools/copart-auctions') {
      return route.fulfill({ contentType: 'text/html', body: '<!doctype html><title>Copart auction fixture</title>' });
    }
    const records = route.request().postDataJSON();
    if (route.request().method() === 'POST') sent.push(records);
    return route.fulfill({
      status: !dealerReady ? 401 : records?.some(record => record.lot === rejectedLot) ? 409 : 200,
      contentType: 'application/json', body: '{"ok":true}',
    });
  });

  const page = context.pages()[0];
  await page.goto('https://www.copart.de/auctionDashboard');
  const iframe = page.frameLocator('iframe');
  await iframe.getByRole('button', { name: 'Auktionsmonitor', exact: true }).click();
  assert.match(await iframe.getByRole('listitem').innerText(), /50740001.*Test car/s);
  assert.match(await iframe.getByRole('listitem').innerText(), /2 beobachtete Gebote/);
  await iframe.getByText('Teilweise beobachtet', { exact: true }).waitFor();
  await iframe.getByText(/Monitor gestartet/).waitFor();
  await iframe.getByText(/1 ausstehende Lose/).waitFor();
  const frame = page.frames().find(frame => frame.url() === base);
  assert(frame);
  const worker = context.serviceWorkers()[0] ?? await context.waitForEvent('serviceworker');
  const latest = lot => worker.evaluate(async number =>
    Object.values(await chrome.storage.local.get(null)).filter(row => row?.lot === number)
      .sort((a, b) => b.revision - a.revision)[0], lot);
  const first = await latest('50740001');
  await frame.evaluate(() => {
    const history = document.querySelector('.previousBidsDetails');
    const older = history.cloneNode(true);
    older.innerHTML = '<div class="prevBidStateName">Belgien</div><div class="prevBidStateName">€1.000</div>';
    history.after(older);
  });
  await iframe.getByText(/3 beobachtete Gebote/).waitFor();
  const backfilled = await latest('50740001');
  assert.equal(backfilled.firstBidAt, first.firstBidAt);
  assert(backfilled.lastBidAt > first.lastBidAt);
  assert.equal(backfilled.lastBidAt, backfilled.bids[0].firstSeenAt);
  const dealerPage = await context.newPage();
  await dealerPage.goto('https://hebrosauto.caria.bg/admin/tools/copart-observations');
  await frame.evaluate(() => {
    document.querySelector('.reserve').textContent = 'kein Mindestpreis';
    document.querySelector('svg text').textContent = '€1.300';
    document.querySelector('svg text:last-child').textContent = 'Deutschland';
    document.querySelector('.previousBidsDetails').innerHTML =
      '<div class="prevBidStateName">Tschechien</div><div class="prevBidStateName">€1.200</div>';
  });
  await iframe.getByText(/Kein Mindestpreis bei 1.300,00/).waitFor();
  await frame.evaluate(() => {
    document.querySelector('svg text:nth-child(2)').textContent = 'Abgegebene';
    document.querySelector('svg text:last-child').textContent = 'Gebot!';
  });
  await frame.waitForTimeout(180);
  assert.match(await iframe.getByRole('listitem').innerText(), /Live/);
  assert.equal(await frame.evaluate(() => window.bidEvents), 0);
  await frame.evaluate(() => { document.querySelector('svg text:last-child').textContent = 'Verkauft';
    document.querySelector('svg text:nth-child(2)').textContent = ''; });
  await iframe.getByText(/zzgl\. MwSt\..*Verkauft/).waitFor();
  const stored = await latest('50740001');
  assert.equal(stored.vat, true);
  assert.equal(stored.outcomeLabel, 'Verkauft');
  assert.equal(stored.reserveChanges[1].priceCents, 130000);
  assert.deepEqual(stored.bids.map(bid => [bid.cents, bid.bidder]),
    [[100000, 'Belgien'], [110000, 'Polen'], [120000, 'Tschechien'], [130000, 'Deutschland']]);
  assert(stored.lastBidAt > stored.firstBidAt);
  assert(stored.closedAt >= stored.lastBidAt);
  assert.equal(await frame.evaluate(() => window.bidEvents), 0);
  await worker.evaluate(() => flush());
  await iframe.getByText(/Caria-Synchronisierung ausstehend/).waitFor();
  dealerReady = true;
  await worker.evaluate(() => flush());
  await iframe.getByText('In Caria gespeichert · 0 ausstehende Lose', { exact: true }).waitFor({ timeout: 5000 });
  await iframe.getByText(/Zuletzt synchronisiert/).waitFor();
  assert.deepEqual(sent.at(-1), [stored]);
  assert.equal(await worker.evaluate(async () =>
    Object.keys(await chrome.storage.local.get(null)).filter(key => key.startsWith('copart:')).length), 0);
  await frame.evaluate(() => {
    document.querySelector('lot-header a').href = 'https://copart.de/lot/50740002';
    document.querySelector('bidding-previous-bids').replaceChildren();
    document.querySelector('.reserve').textContent = 'Unter Vorbehalt';
    document.querySelector('svg text').textContent = '€1.500';
    document.querySelector('svg text:nth-child(2)').textContent = 'Bieten!';
    document.querySelector('svg text:last-child').textContent = 'Deutschland';
  });
  await iframe.getByText(/Los 50740002/).waitFor();
  await frame.evaluate(() => {
    document.querySelector('lot-header a').href = 'https://copart.de/lot/50740003';
    document.querySelector('svg text').textContent = '€1.700';
  });
  await iframe.getByText(/Los 50740003/).waitFor();
  const advanced = await latest('50740002');
  const newLot = await latest('50740003');
  assert.equal(advanced.closingBidCents, 150000);
  assert.equal(advanced.closingReserve, 'conditional');
  assert.equal(advanced.outcomeLabel, null);
  assert.notEqual(newLot.id, advanced.id);
  assert.deepEqual(newLot.bids.map(bid => bid.cents), [170000]);
  await frame.evaluate(() => {
    document.querySelector('widget').outerHTML = '<table><tr><td><div>Keine Live Auktionen</div></td></tr></table>';
  });
  await iframe.getByRole('listitem').filter({ hasText: /Los 50740003/ })
    .getByText(/Los beendet · Ergebnis unbekannt/).waitFor();
  const closed = await latest('50740003');
  assert.equal(closed.closingReserve, 'conditional');
  assert.equal(closed.closingBidCents, 170000);
  assert.equal(closed.outcomeLabel, null);
  assert(closed.closedAt >= closed.lastBidAt);
  rejectedLot = '50740002';
  await worker.evaluate(() => flush());
  await iframe.getByText(/Caria hat Beobachtungen abgelehnt · 1 ausstehende Lose/).waitFor();
  assert(await latest('50740002'));
  assert.equal(await latest('50740003'), undefined);
  await context.unroute(base);
  const openingDoc = doc.replace('<text>Bieten!</text><text>Tschechie...</text>', '<text>Startgebot</text>')
    .replace('class="previousBidsDetails"', 'class="unused-previous-bids"');
  await context.route(base, route => route.fulfill({ contentType: 'text/html', body: openingDoc }));
  await frame.goto(base);
  await iframe.getByRole('button', { name: 'Auktionsmonitor', exact: true }).click();
  // The same fixture lot starts with an explicitly displayed opening price.
  await iframe.getByText('Startpreis beim Einstieg sichtbar', { exact: true }).waitFor();
  await frame.evaluate(() => {
    const widget = document.querySelector('widget');
    widget.hidden = true;
    setTimeout(() => { widget.hidden = false; }, 3300);
  });
  await iframe.getByText('Teilweise beobachtet', { exact: true }).waitFor();
  assert.equal((await latest('50740001')).coverage, 'partial');

  const germanSearch = 'https://suchen.mobile.de/fahrzeuge/search.html?cn=DE&dam=false&isSearchRequest=true&s=Car&vc=Car&ms=%3B%3B%3BTest+car';
  await context.route(germanSearch, route => route.fulfill({
    contentType: 'text/html; charset=utf-8', body: '<div data-testid="result-list"><a href="?id=1" data-testid="base-result-listing-1-link">4.000 €</a>' +
      '<a href="?id=2" data-testid="base-result-listing-2-link">6.000 €</a></div>',
  }));
  await dealerPage.goto('https://hebrosauto.caria.bg/admin/tools/copart-auctions');
  const status = await dealerPage.evaluate(() => new Promise(resolve => {
    window.addEventListener('message', event => {
      if (event.data?.type === 'caria-copart-status-result' && event.data.id === 'status-fixture') resolve(event.data);
    });
    window.postMessage({ type: 'caria-copart-status', id: 'status-fixture' }, location.origin);
    setTimeout(() => resolve(null), 3000);
  }));
  assert.equal(status?.pending, 2);
  assert(Number.isFinite(Date.parse(status?.startedAt)));
  assert(Number.isFinite(Date.parse(status?.syncedAt)));
  const market = await dealerPage.evaluate(search => new Promise(resolve => {
    const id = 'fixture';
    window.addEventListener('message', event => {
      if (event.data?.type === 'caria-copart-market-result' && event.data.id === id) resolve(event.data);
    });
    window.postMessage({ type: 'caria-copart-market-search', id, search }, location.origin);
    setTimeout(() => resolve(null), 15000);
  }), germanSearch);
  assert.deepEqual(market, { type: 'caria-copart-market-result', id: 'fixture', status: 'read',
    sample: { count: 2, medianCents: 500000, p25Cents: 450000, p75Cents: 550000 } });
  assert.equal(context.pages().some(tab => tab.url() === germanSearch), false);
  console.log('Copart extension browser fixture passed');
} finally {
  await context?.close();
  await rm(profile, { recursive: true, force: true });
}
