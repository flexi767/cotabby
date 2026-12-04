window.addEventListener('message', async event => {
  if (location.pathname !== '/admin/tools/copart-auctions' || event.origin !== location.origin ||
      event.source !== window) return;
  if (event.data?.type === 'caria-copart-status' && typeof event.data.id === 'string') {
    const values = await chrome.storage.local.get(null).catch(() => null);
    if (!values) return;
    const pending = new Set(Object.entries(values)
      .filter(([key]) => key.startsWith('copart:')).map(([, record]) => record.lot)).size;
    window.postMessage({
      type: 'caria-copart-status-result', id: event.data.id,
      startedAt: values.copartMonitorStartedAt, syncedAt: values.copartLastSyncAt, pending,
    }, location.origin);
    return;
  }
  if (event.data?.type !== 'caria-copart-market-search') return;
  const { id, search } = event.data;
  if (typeof id !== 'string' || typeof search !== 'string') return;
  const result = await chrome.runtime.sendMessage({ type: 'copart-german-market', search }).catch(() => null);
  window.postMessage({
    ...result, type: 'caria-copart-market-result', id, status: result?.status ?? 'unavailable',
  }, location.origin);
});
