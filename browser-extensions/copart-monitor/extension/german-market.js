// This function runs in the browser's isolated world on the public search page. Raw ads stay there.
function readGermanPrices(expected) {
  if (location.origin !== "https://suchen.mobile.de" || location.pathname !== "/fahrzeuge/search.html") return { status: "unavailable" };
  function filters(address) {
    const query = new URL(address).searchParams;
    for (const name of new Set(query.keys())) {
      if (/^(?:utm_[a-z_]+|gclid|dclid|fbclid|msclkid|_ga|_gl)$/i.test(name)) query.delete(name);
    }
    query.sort();
    return query.toString();
  }
  if (filters(location.href) !== filters(expected)) return { status: "unavailable" };
  if (document.readyState === "complete" && /^(?:access denied|zugriff verweigert)\b/i.test(document.title.trim())) return { status: "unavailable" };
  const visible = dialog => dialog.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true });
  const dialogs = document.querySelectorAll('#mde-consent-modal, #mde-consent-modal-dialog, #onetrust-banner-sdk, [role="dialog"][aria-modal="true"], [role="alertdialog"][aria-modal="true"], dialog:modal');
  if (Array.from(dialogs).some(visible)) return { status: "unavailable" };
  const consentDialogs = document.querySelectorAll('dialog[open], [role="dialog"], [role="alertdialog"]');
  if (Array.from(consentDialogs).some(dialog => visible(dialog) &&
    /consent|cookies?|privatsph[aä]re|datenschutz|einwilligung|zugriff verweigert|access denied/i.test(dialog.innerText))) return { status: "unavailable" };
  const results = document.querySelector('[data-testid="result-list"]');
  const cards = results?.querySelectorAll('a[data-testid^="base-result-listing-"][data-testid$="-link"]') ?? [];
  const seen = new Set();
  const prices = [];
  for (const card of cards) {
    const id = new URL(card.href, location.href).searchParams.get("id") ?? card.href;
    if (!card.hasAttribute("href") || seen.has(id)) continue;
    const match = card.innerText.split("\n").map(line => /^\s*([\d.]+)(?:,(\d{2}))?\s*€\s*$/.exec(line)).find(Boolean);
    if (!match) continue;
    const price = Number(match[1].replaceAll(".", "")) * 100 + Number(match[2] ?? "0");
    if (!Number.isSafeInteger(price) || price <= 0 || price > 999_999_999) continue;
    seen.add(id);
    prices.push(price);
    if (prices.length === 40) break;
  }
  if (prices.length) return { status: "read", prices };
  const label = document.querySelector('[data-testid="result-list-header"]')?.innerText ?? "";
  if (cards.length === 0 && /^\s*0\s+(?:Angebote|Treffer)\b/im.test(label)) return { status: "read", prices: [] };
  return null; // the results can still be rendering
}

const germanOrigin = 'https://suchen.mobile.de';
const germanPath = '/fahrzeuge/search.html';
const unavailableMarket = { status: 'unavailable' };
let marketRequest;
let lastMarketRead = 0;

function marketBand(prices) {
  if (!prices.length) return null;
  prices.sort((a, b) => a - b);
  const atPercentile = pct => {
    const index = (prices.length - 1) * pct;
    const low = Math.floor(index);
    return Math.round(prices[low] + (prices[Math.ceil(index)] - prices[low]) * (index - low));
  };
  return { count: prices.length, p25Cents: atPercentile(0.25), medianCents: atPercentile(0.5), p75Cents: atPercentile(0.75) };
}

function checkedGermanSearch(search) {
  if (typeof search !== 'string' || search.length > 600) return null;
  const url = URL.parse(search);
  if (!url || url.origin !== germanOrigin || url.pathname !== germanPath || url.username || url.password || url.hash) return null;
  const required = { cn: 'DE', dam: 'false', isSearchRequest: 'true', s: 'Car', vc: 'Car' };
  const names = new Set(url.searchParams.keys());
  if (names.size !== [...url.searchParams].length) return null;
  for (const name of names) if (!Object.hasOwn(required, name) && !['ms', 'fr', 'ml'].includes(name)) return null;
  for (const [name, value] of Object.entries(required)) if (url.searchParams.get(name) !== value) return null;
  if (!/^;;;[^;\r\n]{1,160}$/.test(url.searchParams.get('ms') ?? '')) return null;
  for (const key of ['fr', 'ml']) {
    if (url.searchParams.has(key) && !/^\d{1,7}:\d{1,7}$/.test(url.searchParams.get(key))) return null;
  }
  return url.href;
}

async function sampleGermanMarket(search, windowId) {
  const tab = await chrome.tabs.create({ active: false, windowId });
  try {
    await chrome.tabs.update(tab.id, { url: search });
    const deadline = Date.now() + 12_000;
    do {
      const current = await chrome.tabs.get(tab.id);
      if (current.status === 'complete') {
        const [{ result }] = await chrome.scripting.executeScript({
          target: { tabId: tab.id }, func: readGermanPrices, args: [search],
        });
        if (result?.status === 'read') return { status: 'read', sample: marketBand(result.prices) };
        if (result?.status === 'unavailable') return unavailableMarket;
      }
      await new Promise(resolve => setTimeout(resolve, 600));
    } while (Date.now() < deadline);
    return unavailableMarket;
  } finally {
    await chrome.tabs.remove(tab.id).catch(() => {});
  }
}

chrome.runtime.onMessage.addListener((message, sender, reply) => {
  if (message?.type !== 'copart-german-market' || sender.frameId !== 0 ||
      sender.origin !== 'https://hebrosauto.caria.bg' || sender.tab?.windowId == null) return;
  const search = checkedGermanSearch(message.search);
  if (!search || (marketRequest && marketRequest.search !== search) ||
      (!marketRequest && Date.now() - lastMarketRead < 3000)) {
    reply(unavailableMarket);
    return;
  }
  if (!marketRequest) {
    lastMarketRead = Date.now();
    const result = sampleGermanMarket(search, sender.tab.windowId).catch(() => unavailableMarket)
      .finally(() => { marketRequest = undefined; });
    marketRequest = { search, result };
  }
  marketRequest.result.then(reply);
  return true;
});
