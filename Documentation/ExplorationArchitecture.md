# Exploration architecture

Moves remains authoritative in SwiftData and CloudKit. Exploration is derived
in bounded background slices and stored outside the model store:

```text
Moves / Visits
    -> ExplorationWorkQueue (durable, leased day identifiers)
    -> MoveRouteGeometry / importedRouteData
    -> MVEXPLR1 source shards
    -> canonical 64x64 block cache
    -> render hierarchy, geography, statistics, passport, achievements,
       and DEBUG-only presentation snapshots
```

## Work scheduling

`ExplorationWorkQueue` is a file-backed actor queue. It coalesces work by day,
orders live work before synchronized/imported work and historical backlog, puts
the newest day first among live work, and
uses leases that automatically become retryable after cancellation, expiration,
process termination, or device restart. Import and recording paths enqueue only
compact day keys; they do not rasterize routes or write Exploration files on
their initiating actors.

The preparation worker claims at most one day per invocation by default. It
uses a dedicated `@ModelActor`, reads route geometry through
`MoveRouteGeometry`, increments shard revisions for replacement, and atomically
updates the local cache. Flight evidence remains a separate layer and is
excluded from standard coverage by default.

Rasterization and route-day preparation use Codable cursors rather than
materializing a day's complete cell list. A cursor records the source identity,
source revision, route/segment position, and any in-progress antimeridian line;
the consumer advances it in bounded batches and leaves the current cell
retryable when a batch is cancelled or throws. A replacement or tombstone with
a newer source revision invalidates the checkpoint before publication, so a
partial source cannot be reported as complete. Antimeridian segments are
wrapped through the short path and split at the ±180° edge for rendering.

Release builds get execution time from three places, all bounded by the same
single-flight worker and resource gates (Low Power Mode, thermal pressure,
active import): the iOS `BGProcessingTask`, one short window of at most 20
seconds after Moves leaves the screen (at most every ten minutes, cancelled on
return), and on macOS an `NSBackgroundActivityScheduler` window every quarter
hour or so. A window runs slices until its deadline or until the backlog is
empty. A day that fails is handed to the queue with exponential backoff and the
historical cursor moves past it. Slices that only pause a day do not count as
failures.

Debug builds, which show the map, also draw the queued days among the 14 most
recent when Moves becomes active, and every few seconds while the prepared map is
open. This pass takes only those days, newest first, ignores their backoff, and
draws their zoom levels at once. The open map also does this in Low Power Mode;
the other resource gates still apply and the map names the one that stops it.
Release builds do not run this pass.

Production preparation persists each day's source revision, route and coordinate
offset, unfinished line, visit-disk position, and compact country facts alongside
private staged blocks in `v1/preparation-days`. A slice retains only bounded
coordinate and bitmap batches; compact imported routes are read directly from
their existing payload. Block writes precede cursor writes, so interrupted work
can safely replay cells. The complete canonical shard is streamed to a private
file before publication; its assembly offset, block index, and checksum share
the same durable cursor, and a retry truncates uncommitted trailing bytes.
Reads map complete shard bytes and decode blocks on demand. A
changed source revision discards only that day's staging. A fresh source context
rechecks the revision before publication. Source, merged-cache, render, and
country-index journals make publication retryable; historical progress advances
only after these stages complete.

SwiftData still exposes each compact route payload as one `Data` value. The
worker releases it between routes and bounds decoded coordinate batches; it does
not expand a complete imported route into location objects or coordinate arrays.
Source preparation no longer hashes a whole day's raw history before doing work.
An initial native SwiftData history token supplies a stable per-job generation;
a paged UUID/PersistentIdentifier manifest records routes, visits, and endpoint
membership without fetching their geometry payloads. Native history guards the
manifest and streamed work before resuming, accepting, and publishing. Interior
edits, relationship reassignment, relevant deletion, and pruned bookmarks restart
only private work. Unknown deletion provenance is handled conservatively.
Unrelated recording advances the validation bookmark without restarting progress.
Each guard processes at most eight transactions and 256 changes, with a durable
position inside a transaction. Native transactions are selected from the correct
authoritative store rather than the independent map-cache store. Exploration
does not prune native history or add synced generation fields. See
[Apple's SwiftData history guidance](https://developer.apple.com/documentation/swiftdata/fetching-and-filtering-time-based-model-changes).

New dirty queue generations capture a fresh baseline; retry leases and ordinary
continuation retain their cursor. Ready queue work takes priority over the
background reconciliation sweep. The native SDK still materializes one fetched
transaction's change array and one accessed encoded route payload; application
processing, decoded coordinates, bitmaps, and persisted continuation are bounded.
Physical-device peak-memory and background-grant validation remain required.

## Route geometry

Preparation draws what the timeline shows: an edited route, otherwise imported or
tracked GPS, otherwise the stored street or rail match for the move, otherwise the
recorded fixes. Preparation itself never uses the network. Storing a match queues
its day again. Flights keep their recorded points in the optional flight layer.

Recent trips are matched by the timeline's own scheduler. In debug builds with
preparation switched on, each background window also matches a few older trips,
newest first, and pauses before the shared Apple Maps and Overpass limits. Release
builds do not match history on their own.

## Derived data

The merged block cache is disposable and rebuilt from source shards. A new
day revision that only adds cells is OR-ed into the existing blocks without
reading other days; removed cells, rejected revisions, missing blocks and
journals from older builds rebuild the affected blocks from every contributing
source. The merged cache also
invalidates the compact statistics snapshot and affected render-hierarchy
tiles when a source shard changes. Render artifacts use schema version 2 and
store a 64x64 grayscale coverage mask plus exact canonical cell counts for
standard and flight coverage. Leaf masks are the exact union of non-flight
layers and the independent flight layer. Parent masks are regenerated bottom
up from the four persisted children with area-averaged coverage and a faint
minimum visible cue for sparse routes at world scale; their exact cell counts
are summed from disjoint child extents. Incremental edits therefore
replace only the affected leaf and ancestor branch while preserving unchanged
siblings. A durable dirty-block journal survives cancellation and retries
derived writes from the canonical merged blocks. Old, malformed, or missing
render files are treated as unavailable derived data.

The DEBUG map uses one world-sized MapKit overlay whose renderer draws the fog
synchronously from the render tiles. It shares MapKit's Web Mercator camera, so
the fog remains georeferenced through continuous pan and zoom. MapKit keeps the
previous zoom level on screen until a synchronous renderer has drawn the next
one; an `MKTileOverlay` answers asynchronously and leaves the map without fog in
between, so do not return to it. A missing render tile means unexplored. Fog
images are kept in a bounded LRU cache, and an update redraws only the changed
blocks. The canonical leaf blocks remain the source for exact Fog import/export.

Opening the map first draws dirty blocks an interrupted window left behind and
merged blocks that have no render tile, as in older installations. This compares
file names only and does not read source history.

Statistics use latitude-aware spherical cell area over the Web Mercator cell
footprints. Country and first-level region attribution is derived from bundled
offline boundaries and never changes canonical cells. Manual travel evidence
is kept in a separate atomic JSON store with explicit status/provenance; it
can add a passport entry without pretending that a route was recorded.
Achievement state is also derived and persisted separately so unlock dates are
stable across rebuilds. All current presentation surfaces are DEBUG-only and
read prepared files/snapshots; map presentation does not retain the entire
hierarchy in memory.

The derived country-presence index stores compact dated source facts. The source
preparation cursor accumulates move/visit counts, distance/duration shares,
presence dates, and status/provenance without revisiting raw history. Country
boundary intersections retain crossings even when both route endpoints are in
one country; bounds and safe interior checks avoid unnecessary polygon work.
Ground travel supplies transit evidence, supported stays of at least five minutes
can supply visited evidence, and flight-only crossings do not become visits.
Unresolved geometry shares remain unassigned. Exact country raster totals remain
the statistics builder's responsibility; source facts do not fabricate cell
counts. Per-country reverse indexes and summaries serve queries without scanning
all day files. A small update journal repairs interrupted writes to both index
directions. Missing or older geographic/source metadata reports partial facts.
Undated Fog imports never acquire invented Timeline dates.

The DEBUG reset action removes disposable shards, merged blocks, render data,
derived snapshots and queue/checkpoint state. It deliberately preserves manual
travel evidence, which is an explicit user-owned input rather than disposable
preparation output.

Explicitly classified flight Moves also have a DEBUG-only lazy ticket generator.
Its recipe is versioned and deterministic from the stable Move ID, date, and
known endpoint countries. The artifact is clearly a Moves keepsake and never
fabricates airline, airport, booking, passenger, or machine-readable boarding
pass data.

The synthetic shard benchmark in `MovesTests/ExplorationTests.swift` currently
encodes approximately 100,000 cells in 13,100 bytes, 1,000,000 cells in
127,721 bytes, and 10,000,000 cells in 1,272,359 bytes on the current codec.
These are uncompressed deterministic bitmap-shard sizes, not cloud-transfer
measurements.

## Synchronization boundary

Authoritative SwiftData/CloudKit changes are sufficient for local convergence;
this implementation does not require a separate source-shard synchronization
service. Immediate mutation/import hooks enqueue compact day keys. A rolling,
bounded background revision sweep in the existing preparation pipeline catches
saves that outlive their asynchronous enqueue, older inserted days, remote
edits, and deletions. Its cursor lives in the preparation checkpoint, and its
completed-revision receipts share the raster staging contract. A completed sweep
is throttled for a day; convergence also depends on subsequent worker grants.
Deleted Timeline days publish empty replacement contributions. Undated imported
Fog sources are independent inputs and are never deleted by this sweep.

Only source shards are candidates for any future transport. The merged cache,
render hierarchy, statistics, decoded blocks, and presentation snapshots are
device-local and disposable. No cell, block, tile, render tile, or statistic is
stored as a SwiftData or CloudKit record.

Transport selection remains intentionally deferred until iCloud Drive and
private CloudKit/CKAsset benchmarks cover bootstrap, incremental replacement,
conflicts, cancellation, and Timeline contention.

## Geographic attribution

The debug layer includes vendored country-level and first-level Natural Earth
datasets in `Moves/ExplorationCountryBoundaries.json` and
`Moves/ExplorationAdministrativeBoundaries.json`. They are derived from
public-domain/PDDL Natural Earth distributions and record source metadata.
The resolver clips candidate administrative polygons against each canonical
Web-Mercator cell and assigns the largest covered area with deterministic ID
tie-breaking. A sample fallback exists only for incomplete/disputed source
geometry; it never changes raster identity.

Presentation projection is kept behind `ExplorationMapProjection`. The current
Web-Mercator adapter consumes geographic value types and is not part of shard
addressing. A future Equal Earth/Apple adapter can therefore reuse the same
Fog cell and render hierarchy identities without re-indexing history.

Source replacement is revision-aware. A higher revision replaces the complete
source contribution, including an intentional empty tombstone. Older revisions
are ignored, so delayed transport cannot resurrect deleted coverage; equal
revisions use the encoded shard bytes as a deterministic convergence tie-break.
Affected blocks are rebuilt locally rather than rebuilding the global raster.

Country IDs are additionally grouped by the explicit product policy in
`ExplorationGeopoliticalPolicy.swift`. The debug statistics distinguish UN
member-coded evidence from territories, dependencies, and other broader
entities. This is a display classification, not a claim about sovereignty or
historical borders.
