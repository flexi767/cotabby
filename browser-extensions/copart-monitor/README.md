# Copart Auktionsmonitor for Opera

Load the `extension` directory as an unpacked extension from `opera://extensions`.
Open or reload the Copart Germany dashboard and join the desired lane in Copart.
The Auktionsmonitor control at the bottom right shows ongoing lots and the last
lot that advanced while the dashboard was open. Opera records the visible
bid history in the background while that dashboard frame is running.

The capture uses Copart's displayed amounts, bidder labels, VAT flag and
reserve labels. Bid counts are based on the visible history. The first and last
bid timestamps mark when Opera first and most recently added a bid to a lot's
record. Each bid also has its own first-observed timestamp. Copart can limit or
abbreviate this information, especially when Opera joins a live auction. A
reserve change records the displayed price when available. The last observed
bid and Copart's explicit sale result are saved separately. The extension has
no bid controls.

The Opera profile queues records locally and synchronizes them to the
signed-in Hebros Auto Caria dealer. Use a Caria owner or manager session at
`https://hebrosauto.caria.bg`. Caria returns captured snapshots for a given lot
from `/admin/tools/copart-observations?lot=<number>` after the backing release.
Until then, Opera keeps observations in its local queue.

```sh
bun install
bun run browser:install
bun run test
```

The monitor shows when it started, the time of the last confirmed Caria sync,
and the number of distinct lots still queued. A lot is marked partial if bids
were already visible at the first observation or its lane stopped being visible
for at least three seconds. Seeing the opening price does not establish that
every bid was captured.

Open Tools → Watched auctions → Copart in the Hebros Auto admin to browse
captured lots. The market comparison reads the public mobile.de search in an
inactive Opera tab that closes after sampling. If the results cannot be read,
use the market link or enter the expected resale price manually. Mobile.bg
uses Caria's existing crawl transport.
