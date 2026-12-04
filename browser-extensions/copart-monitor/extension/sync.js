const dealer = 'https://hebrosauto.caria.bg';
const route = '/admin/tools/copart-observations';
const queued = 'copart:';
let busy = false;

async function sendInDealerTab(records) {
  // A same-origin request in an inactive dealer tab uses the existing Caria
  // session and the same origin checks as an ordinary admin request.
  const [existing] = await chrome.tabs.query({ url: dealer + route });
  const tab = existing ?? await chrome.tabs.create({ url: dealer + route, active: false });
  try {
    for (let attempt = 0; attempt < 30; attempt++) {
      const info = await chrome.tabs.get(tab.id);
      if (info.status === 'complete') break;
      await new Promise(resolve => setTimeout(resolve, 300));
    }
    const [{ result }] = await chrome.scripting.executeScript({
      target: { tabId: tab.id },
      args: [dealer, route, JSON.stringify(records)],
      func: async (origin, path, body) => {
        if (location.origin !== origin || location.pathname !== path) return false;
        const response = await fetch(path, {
          method: 'POST', credentials: 'same-origin', redirect: 'error',
          headers: { 'Content-Type': 'application/json', Accept: 'application/json' },
          body, signal: AbortSignal.timeout(8000),
        });
        return response.ok && (await response.json()).ok === true;
      },
    });
    return result === true;
  } finally {
    if (!existing) await chrome.tabs.remove(tab.id).catch(() => {});
  }
}

async function flush() {
  if (busy) return;
  busy = true;
  try {
    const storage = await chrome.storage.local.get(null);
    const latest = new Map();
    const keys = new Map();
    for (const [key, record] of Object.entries(storage)) {
      if (!key.startsWith(queued)) continue;
      if (!keys.has(record.id)) keys.set(record.id, []);
      keys.get(record.id).push(key);
      if ((latest.get(record.id)?.revision ?? 0) < record.revision) latest.set(record.id, record);
    }
    const records = [...latest.values()].sort((a, b) => a.updatedAt.localeCompare(b.updatedAt));
    if (!records.length) return;
    for (let index = 0; index < records.length; index += 8) {
      const batch = records.slice(index, index + 8);
      if (!(await sendInDealerTab(batch))) throw new Error('Caria could not confirm the observations');
      // Only remove the keys read by this flush. A new revision may have arrived
      // from Opera while the dealer tab was saving the batch.
      await chrome.storage.local.remove(batch.flatMap(record => keys.get(record.id)));
    }
    await chrome.storage.local.set({ copartSyncState: 'In Caria gespeichert' });
  } catch {
    await chrome.storage.local.set({ copartSyncState: 'In Opera gespeichert · Caria-Synchronisierung ausstehend' });
  } finally {
    busy = false;
  }
}

chrome.alarms.onAlarm.addListener(alarm => {
  if (alarm.name === 'copart-sync') void flush();
});
chrome.alarms.get('copart-sync').then(alarm => {
  if (!alarm) chrome.alarms.create('copart-sync', { periodInMinutes: 1 });
});
