# Exploration performance gate

Exploration work is intentionally lower priority than recording, timeline
navigation, scrolling, search, imports, and launch.

Current bounds:

- one `DayTimeline` per preparation slice by default;
- one complete `DayTimeline` source unit per commit; route and visit inputs are
  no longer silently truncated by per-day counts;
- durable route/coordinate/line/visit continuation within that day, with private
  per-block output; the default raster slice budgets are 65,536 cells, 2,048
  coordinates, 64 routes, and twenty seconds, also respecting the grant deadline;
- imported payload coordinates are read in chunks, and bitmap staging keeps at
  most 64 blocks in memory; final canonical shards are streamed and mapped;
- final shard assembly also continues across slices, with at most 128 block
  records or five seconds per assembly batch and a durable file offset/checksum;
- one durable queue claim at a time;
- a source manifest of at most 64 route/visit records per source batch (five
  seconds maximum, also respecting the grant deadline), with geometry payloads
  excluded from the metadata projection;
- native source-generation validation of at most eight transactions and 256
  changes per call, with durable transaction/change positions; unrelated
  recording does not restart the source;
- 16 Fog tile shards per cache merge batch;
- day publication merges 32 blocks and renders 64 blocks per durable cursor
  step, so shared ancestor tiles are written once per batch;
- dated country-presence entries are generated as derived data and updated or
  removed per source day;
- block rebuilds use a versioned block-to-source manifest; updates that only add
  cells union into the existing canonical block, while removals read only source
  shards that contribute to affected blocks;
- background windows publish each day's merged blocks at once but draw the zoom
  levels once per 32 days (and at the end of the window); deferred blocks wait in
  the dirty-block journal. A single slice still draws its own day;
- country attribution skips border edges that cannot reach a segment and
  remembers, per process, which 0.1° tiles contain no border at all;
- render updates consume affected canonical blocks, and country presence is
  stored as per-day files so normal day processing does not rewrite all history;
- render hierarchy updates rebuild only changed leaf tiles and their 16
  affected ancestor levels from persisted four-child inputs; fog images are
  drawn on MapKit's drawing threads and held in a bounded 256-entry cache, where
  unexplored tiles take no image;
- the pass over recent days (debug builds only) covers at most 14 days with up
  to 20 slices each, and nothing when they are unchanged;
- interrupted render updates remain in a durable dirty-block journal and retry
  from the merged canonical cache rather than scanning source history on map
  open;
- the manifest has a pending-mutation journal and a one-time full rebuild path
  for legacy stores or crash recovery;
- country attribution prefilters each multipolygon component by its own bounds
  before exact cell-clipping work;
- normal day-country facts are collected from source segments during preparation,
  without a second per-cell polygon scan; country-day and summary queries read
  their compact country indexes;
- coordinate chunks are released between slices; compact revisions are checked
  again before publication and a rolling background sweep repairs missed hooks;
- leases and exponential per-item retry backoff make cancellation, process
  termination, and transient failures retryable without monopolizing a window;
- no Exploration fetch is launched from SwiftUI body evaluation.

The former whole-day source fingerprint scan (#163) has been removed. Native
SwiftData history provides a stable source generation and detects interior edits,
reassignment, deletion, and expired bookmarks; compact membership is paged before
geometry streaming. Native SDK calls still expose one transaction's complete
change array or one encoded SwiftData payload at a time. These framework atomic
allocations must be included in device peak-memory measurements; the app does
not expand a whole day into decoded geometry or bitmap arrays.

Exploration shards, checkpoints, queues, caches, and indexes use
`NSFileProtectionCompleteUntilFirstUserAuthentication`. This keeps derived
Exploration available to background work after the first unlock following
reboot, including while the device is locked. These files contain derived
travel-presence and raster data, so this trades the stronger between-unlocks
protection of `NSFileProtectionComplete` for background availability. The
authoritative SwiftData/CloudKit timeline and user-selected Fog archives keep
their existing protection. Existing files are migrated in resumable batches
only inside `Application Support/Moves/Exploration`.

The DEBUG worker is disabled until its existing preparation flag is enabled.
Release builds currently enable hidden preparation automatically through
`ExplorationPreparation.isEnabled()`; this change preserves that existing
policy. Earlier versions of this document incorrectly described all builds as
default-disabled. Automatic enablement is not evidence that the device-history
or pre-UI performance gate has passed. The DEBUG build contains `OSSignposter`
instrumentation and the file-backed stages are separable in Instruments.

Verification executed on 21 December 2026 with Xcode 27.3, iPhone 18 Pro /
iOS 27.2 Simulator, Debug build: a temporary synthetic backfill of 120 days
with three routes each around one shared home area (377 blocks) took 294 s
before these changes and 42-49 s after; re-preparing one edited day went from
1.6 s to about 0.3 s. This is a relative simulator measurement, not a device,
battery or multi-year result.

Earlier verification executed on 3 December 2026 with Xcode 27.2 (27B52):

- iPhone 18 Pro / iOS 27.2 Simulator, serial testing: the final integrated set
  passed 126 tests; nine endpoint/presentation-cache tests then passed through
  `test-without-building` (135 distinct passing tests);
- the native-generation follow-up passed 92 tests, including dense Health data
  during continuous unrelated recording, expired work budgets, interior edits
  and reassignment, pruned history, authoritative/local-cache store selection,
  cleanup after a partial day's remote deletion, and a source change after
  publication that must produce a strictly newer shard revision;
- generic macOS Debug build passed;
- coverage includes exact final cells for 1/64/65/200 distinct routes, a
  1,025-point compact route across cancellation and assembly replay, 10,000-point
  random-access decoding, canonical streaming bytes, source edits/deletions,
  remote-style saves without enqueue hooks, queue/index recovery, country facts,
  borders/flight exclusions, and bounded Today/presentation checks;
- the existing 100k/1m/10m synthetic shard-storage check passed in the first
  backend run and was excluded from the correction run; this is not a multi-year
  source-history, peak-memory, battery, or physical-device performance result;
- an earlier broader core run executed 171 tests with 19 failed assertions in
  13 older TimelineAssembler methods. Source comparison did not identify these
  as Regular Place regressions, but baseline execution was not performed. The
  full suite is not established green; detailed failures remain in #199;
- the first native-generation run exposed validator catch-up starvation (two
  assertions in one test); bounded multi-transaction catch-up fixed it. The
  passing follow-up also includes the publication revision-race regression;
- no signed-device tracking/background or rollout gate is claimed passed.

The map presentation treats any coverage in a mask pixel as explored, so a
single route stays visible at every zoom level. Canonical cells and counts are
unaffected.

The MapKit tile rendering change still needs device measurements for frame
time, cold time-to-first-fog-frame, CPU, peak memory, and cache hit rate. The
current environment has no physical-device gesture run, so the
Europe-to-Atlantic-to-South-America pan and zoom sequence remains a manual
verification step.

Manual device procedure: build the DEBUG app, open Exploration Debug → Open
prepared map, and begin at the global view. Record a screen capture while
zooming to Europe, Northern Germany, Hamburg/Bremen, and street scale. Pan
continuously west across the Atlantic to South America, then back east to
Europe. Repeat in Standard and Satellite styles and with Include flights both
off and on. At each stop, compare known coastline/road positions with fog
edges and check for transient bright rectangles or camera jumps. Use Instruments
Core Animation and Allocations during the gesture, and record first useful
frame time, frame-time spikes, CPU, peak memory, and cache hit rate with a
10-year prepared dataset while background preparation is active.

Still required before enabling automatic preparation or normal Exploration UI:

1. Capture cold/warm launch, Timeline scroll/navigation, historical-day open,
   search, large-import throughput, CPU, memory, and main-thread hitch baselines
   on representative devices.
2. Repeat those measurements with a multi-year backlog, imported shards, and
   cache rebuilds active.
3. Benchmark iCloud Drive and private CloudKit/CKAsset transport separately.

If any repeat shows a material regression, reduce slice size/concurrency or
defer the work; do not enable the rollout.
