# Copart Auktionsmonitor for Opera

Load the `extension` directory as an unpacked extension from `opera://extensions`.
Open or reload the Copart Germany dashboard and join the desired lane in Copart.
The Auktionsmonitor control at the bottom right shows ongoing lots and the last
lot that advanced while the dashboard was open. Opera records the visible
bid history in the background while that dashboard frame is running.

The capture uses Copart's displayed amounts, bidder labels, VAT flag and
reserve labels. Bid counts and first/last bid timestamps are based on what
Opera saw. Copart can limit or abbreviate this information, especially when
Opera joins an auction in progress. A reserve change records the displayed
price when available. The last observed bid and Copart's explicit sale result
are saved separately. The extension has no bid controls.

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
