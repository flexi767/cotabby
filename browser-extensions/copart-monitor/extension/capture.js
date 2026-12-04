// Runs in the extension's isolated world. Read each lane from its own widget,
// since live and upcoming rows repeat the same lot-header ID.
(() => {
  const upcoming = '.megaFutureLotAreaWrapper, .futureLot';
  const reserveLabels = new Map([
    ['unter vorbehalt', 'conditional'],
    ['kein mindestpreis', 'no_reserve'],
    ['on approval', 'conditional'],
    ['pure sale', 'no_reserve'],
    ['minimum bid', 'minimum'],
    ['mindestpreis', 'minimum'],
  ]);

  function euroCents(text) {
    const match = text.trim().match(/^€\s*(\d{1,3}(?:[.\u00a0 ]\d{3})+|\d+)(?:,(\d{2}))?$/);
    if (!match) return null;
    const cents = Number(match[1].replace(/\D/g, '')) * 100 + Number(match[2] ?? 0);
    return Number.isSafeInteger(cents) && cents <= 2_000_000_000 ? cents : null;
  }

  function lotAnchor(header) {
    for (const anchor of header.querySelectorAll('a[href]')) {
      const url = new URL(anchor.href);
      const match = url.pathname.match(/^\/lot\/(\d{6,12})(?:\/|$)/);
      if (url.protocol === 'https:' && ['www.copart.de', 'copart.de'].includes(url.hostname) && match) {
        return { anchor, number: match[1] };
      }
    }
    return null;
  }

  function readVat(widget) {
    for (const label of widget.querySelectorAll('[id^="lot-details-wrapper-"] label')) {
      if (!/^verkauf zzgl\. mwst\.?$/i.test(label.textContent.trim())) continue;
      const value = label.nextElementSibling?.textContent.trim().toLowerCase();
      if (value === 'ja') return true;
      if (value === 'nein') return false;
    }
    return null;
  }

  function readHistory(widget) {
    return [...widget.querySelectorAll('bidding-previous-bids .previousBidsDetails')]
      .filter(row => row.getClientRects().length && !row.closest(upcoming))
      .flatMap(row => {
        const [bidder, price] = row.querySelectorAll('.prevBidStateName');
        const cents = euroCents(price?.textContent ?? '');
        return cents === null ? [] : [{ cents, bidder: bidder?.textContent.trim() || null }];
      });
  }

  function readLiveLots(doc) {
    const lots = [];
    for (const header of doc.querySelectorAll('[id^="lotDesc-"]')) {
      const widget = header.closest('widget');
      if (!widget || header.closest(upcoming) || !header.getClientRects().length) continue;
      const link = lotAnchor(header);
      if (!link) continue;
      const dial = [...widget.querySelectorAll('bidding-dialer-refactor svg text')]
        .map(node => node.textContent.trim()).filter(Boolean);
      const priceIndex = dial.findIndex(value => euroCents(value) !== null);
      const price = priceIndex === -1 ? null : euroCents(dial[priceIndex]);
      const phase = dial.filter((_, index) => index !== priceIndex).join(' ');
      const headerLines = header.innerText.split('\n').map(line => line.trim());
      const status = headerLines.find(line => reserveLabels.has(line.toLowerCase())) ?? null;
      const outcomeLabel = [...headerLines, phase].find(line =>
        /^(verkauft(?: unter vorbehalt)?|nicht verkauft|zuschlag erteilt|sold(?: on approval)?|not sold)[.!]?$/i.test(line)) ?? null;
      const opening = /startgebot|eröffnungsgebot|starting bid|opening bid/i.test(phase);
      const bidder = /^(bieten|bid now)[!.]?$/i.test(dial[priceIndex + 1] ?? '')
        ? dial[priceIndex + 2] || null : null;
      const cohort = readHistory(widget);
      if (!opening && price !== null && price > 0 &&
          (/abgegebene.{0,8}gebot|bieten|bid now|sold|verkauft/i.test(phase) || outcomeLabel)) {
        cohort.push({ cents: price, bidder });
      }
      lots.push({
        number: link.number, lane: header.id.slice('lotDesc-'.length), title: link.anchor.textContent.trim(),
        vat: readVat(widget), status, reserve: reserveLabels.get(status?.toLowerCase()) ?? null,
        price, openingBidCents: opening ? price : null, outcomeLabel, cohort,
      });
    }
    return lots;
  }

  function newRecord(lot, now) {
    return {
      id: crypto.randomUUID(), revision: 0, lot: lot.number, lane: lot.lane, title: lot.title,
      startedObservingAt: now, updatedAt: now, closedAt: null, closingReserve: null, closingBidCents: null,
      openingBidCents: null, vat: null,
      coverage: lot.cohort.length || lot.outcomeLabel ? 'partial' : lot.openingBidCents !== null ? 'opening' : 'unknown',
      bids: [], firstBidAt: null, lastBidAt: null, reserve: null, reserveLabel: null, reserveChanges: [],
      outcomeLabel: null,
    };
  }

  function observe(record, lot, now) {
    let changed = false;
    function set(field, value) {
      if (record[field] === value) return;
      record[field] = value;
      changed = true;
    }

    if (lot.title) set('title', lot.title);
    if (lot.vat !== null) set('vat', lot.vat);
    if (lot.openingBidCents !== null) set('openingBidCents', lot.openingBidCents);
    if (lot.reserve !== null && lot.reserve !== record.reserve) {
      record.reserveChanges.push({ from: record.reserve, to: lot.reserve, at: now, priceCents: lot.price });
      set('reserve', lot.reserve);
      set('reserveLabel', lot.status);
    }
    for (const { cents, bidder } of lot.cohort) {
      const existing = record.bids.find(bid => bid.cents === cents);
      if (!existing) {
        record.bids.push({ cents, bidder, firstSeenAt: now });
        set('firstBidAt', record.firstBidAt ?? now);
        set('lastBidAt', now);
        changed = true;
      } else if (bidder && (!existing.bidder || (existing.bidder.endsWith('...') && !bidder.endsWith('...')))) {
        existing.bidder = bidder;
        changed = true;
      }
    }
    if (changed) record.bids.sort((a, b) => a.cents - b.cents);
    if (lot.outcomeLabel) {
      set('outcomeLabel', lot.outcomeLabel);
      if (!record.closedAt) {
        closeRecord(record, now);
        changed = true;
      }
    }
    return changed;
  }

  function closeRecord(record, now) {
    record.closedAt = now;
    record.closingReserve = record.reserve;
    record.closingBidCents = record.bids.at(-1)?.cents ?? null;
  }

  globalThis.CopartCapture = { readLiveLots, newRecord, observe, closeRecord };
})();
