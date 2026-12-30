# In-app user guide inventory

The offline help content is implemented in `Moves/MovesHelp.swift` as the shared
`MovesHelpTopic` library. iPhone and iPad users open it from **Settings →
Documentation**. On macOS, **Help → Moves Help** includes these shared topics and
keeps the Mac-specific import queue and keyboard shortcut guides in
`Mac/MovesMacApp.swift`.

Keep this inventory aligned with the topic IDs, entry points, and platform notes
below. The in-app content is the user-facing guide; this file records its scope
and source locations rather than duplicating the guide text.

| Topic ID | User-facing topic | Platforms | Main feature references |
| --- | --- | --- | --- |
| `startHere` | Start Here | iOS, macOS | `Moves/MovesApp.swift`, `Mac/MovesMacApp.swift` |
| `timeline` | Your Timeline | iOS, macOS (Mac has tailored timeline help) | `Moves/ContentView.swift`, `Moves/MovesTimelineViews.swift`, `Moves/MovesDetailViews.swift`, `Mac/MovesMacApp.swift` |
| `tracking` | Tracking & Battery | iOS, macOS overview; recording on iPhone/Watch only | `Moves/MovesSettingsView.swift`, `Moves/RouteTrackingLiveActivity.swift`, `Moves Watch App/` |
| `places` | Places & Regular Places | iOS, macOS overview | `Moves/MovesKnownLocationsView.swift`, `Moves/MovesDetailViews.swift`, `Moves/OtherVisitsAtPlaceView.swift` |
| `routes` | Routes & Move Mapping | iOS, macOS | `Moves/MovesHelp.swift`, `Moves/MovesHistoryMapView.swift`, `Moves/MovesDetailViews.swift`, `Moves/RouteFileImportConfiguration.swift` |
| `searchAndStatistics` | Search, Statistics & Connections | iOS; overview on macOS | `Moves/MovesStatisticsSearchView.swift` |
| `importing` | Importing Data | iOS, macOS | `Moves/RouteFileImport.swift`, `Moves/RouteFileImportConfiguration.swift`, `Moves/ImportQueueViews.swift`, `Moves/HealthWorkoutRouteImporter.swift` |
| `exportAndBackup` | Export, Backup & Sharing | iOS, macOS | `Moves/MovesSettingsView.swift`, `Moves/DailyTimelineBackup.swift`, `Moves/MovesShareViews.swift`, `Mac/MovesMacApp.swift` |
| `sync` | iCloud Sync & Multiple Devices | iOS, macOS; includes per-device import/export times, deferred status, and privacy-safe diagnostics | `Moves/SyncDiagnostics.swift`, `Moves/CloudDataPresencePublisher.swift`, `Moves/CrossDeviceWorkCoordinator.swift` |
| `integrationsAndPrivacy` | Integrations & Privacy | iOS, macOS overview | `Moves/DawarichSync.swift`, `Moves/MovesSettingsView.swift` |
| `widgetsAndWatch` | Widgets, Shortcuts & Apple Watch | iOS, watchOS; supported widgets/actions only | `Moves/MovesAppIntents.swift`, `Moves Widgets/`, `Moves Watch App/` |
| `troubleshooting` | Troubleshooting & FAQ | iOS, macOS | `Moves/MovesHelp.swift`, `Moves/MovesSettingsView.swift` |

## Accuracy and maintenance

- Describe only released user-facing behavior. `#if DEBUG` Exploration and
  Photos controls are not released capabilities and must not be advertised.
- Check the current UI and implementation when changing a feature. Keep platform
  guidance accurate: iPhone records location; macOS provides browsing and data
  workflows, not native location recording.
- Preserve the transport-mode rules and palette-derived colors in Move Mapping.
  Do not create a second static mapping/color table. A move has its transport
  mode's color in every list, map, widget, and shared image, however it was
  recorded; only a live recording uses the route-tracking color.
- Distinguish recorded GPS, imported geometry, map-matched display routes, and
  inferred flight connectors. An inferred connector is never recorded GPS.
- Keep help bundled and text-only unless an accessible, privacy-safe static
  illustration is useful. Opening help must not fetch timeline history or
  initialize tracking, import, map, network, or CloudKit work.
- Update this inventory and the shared help content whenever a documented
  feature, setting, permission, platform entry point, or workflow changes.
- Keep the separate Mac help topics for the sidebar, inspector, route import
  queue, Quick Look, and keyboard shortcuts when those workflows change.

## Regular Place recognition

The shared Places topic covers local recognition within saved radii, accuracy
uncertainty, ambiguous overlapping areas, and protection of manual labels and
deliberate assignments. On iPhone and iPad, selected-day reconstruction rechecks
supported inferred stays. Endpoint and latest-observation labels describe
observations without manufacturing visits. Saved-area matching precedes address
lookup; it works offline. Inferred stays away from Regular Places then get the
address Apple Maps returns for their coordinates, as visits do. Without an
address, or when only a broad area is known, they show coordinates. macOS retains its browsing and Regular Places workflows.

## Points of interest at stays

On iPhone and iPad, a timeline stay of 10 minutes or more can show the name and
category icon of a nearby point of interest, or "Near ..." when several places
are plausible. Nothing is shown when no place is close. Moves sends the
coordinates of the stay to Apple Maps for this and caches the answer on the
device (empty answers for a week; failed lookups not at all). Visits with your
own label and stays at or next to a Regular Place are not looked up. The
suggestion is display only and does not change the visit.

Place details have a Nearby places list with the closest points of interest
(name, category, distance). Opening it sends the visit's coordinates to Apple
Maps unless the answer is already cached; this includes labelled visits and
Regular Places, since the lookup is requested explicitly. Tapping a place sets
it as that visit's label through the normal label editing.

## Inferred departures and transport evidence

A visit the system left open is closed at the start of a following trip when a
same-device fix at that place supports it. It is shown as an approximate stay
until the system reports the real departure. Sparse or stopped location fixes
and step counts do not override well-supported motion activity such as cycling.
A trip is not labelled walking or running when accurate fixes show sustained
movement beyond about 25 km/h over at least a kilometre. When motion history
shows a walk of several minutes before or after a drive or ride, and a location
fix was recorded near the changeover, the walk becomes its own trip.

Speed alone never makes a trip a train ride; its fixes have to lie on railway
tracks. Reconstruct from Recorded Fixes loads the tracks from OpenStreetMap and
needs most accurate fixes within about 60 m of them. A trip that also follows
the driving route from Apple Maps, which receives its start and end, is shown as
a drive. A newly recorded train ride therefore appears as a drive until you
reconstruct that day. A saved train label stays when the tracks cannot be
loaded.

A trip is a flight when it covers more than 1,000 km, when two recorded fixes at
least 150 km apart imply 360 km/h or more, or when that speed was recorded at two
points at least 25 km apart. Nothing is sent to Apple Maps to check this. When motion
history only shows the takeoff, the flight lasts until the first fix at the
destination. A stay close to a major airport from Moves' built-in list suggests
the airport name. A stay there that has no name is titled with the airport
instead of its coordinates.

## Automatic route tracking

Settings > Tracking > Route Tracking > Start when I start moving (on by
default) starts a 30-minute Real Route Tracking session when motion activity
shows about 30 seconds of walking, running, cycling or driving. Reliable
location fixes can also start a session when they show sustained walking or
driving speed. With Always location access and this setting enabled, Moves
keeps a lower-accuracy listener available after long stops to help detect
short departures. Detailed recording uses more battery and can continue while
the trip lasts. iOS controls background delivery, so the start of a trip can
be missing. If you turn a session off, Moves waits 30 minutes before starting
another by itself. Battery and Low Power Mode safeguards still apply.

With automatic gap filling enabled, the timeline can update about every two
minutes as iPhone route fixes are saved. When you stop or the session expires,
Moves refreshes the days recorded with the final saved fixes, including both
days if recording crossed midnight. iOS may defer these updates in the
background.

Toolbar > Show Raw Location Fixes (More menu on iPhone) draws each location fix
iOS delivered as an unconnected dot on the map, which helps explain why a walk
or stay looks the way it does. It mirrors Settings > Route display.

## Time zones, guesses and detection

Settings > Tracking > Check railway tracks automatically (off by default)
compares newly recorded trips with OpenStreetMap railway tracks. The areas
around those trips are sent to overpass-api.de; for a long trip these are
small areas that roughly show its course. Timestamps and device identifiers
are not sent.

The first time a trip could have been compared, the timeline asks once whether
to recognize train rides. **Allow** turns on this setting and Draw train trips
along the tracks; **Not Now** leaves both off and is not asked again. Every
motorized trip with at least three accurate fixes is then checked, up to 12
requests an hour.

If Moves notices a CarPlay or car audio connection while recording your
location, it treats that trip as a car ride rather than a train. Bluetooth
headphones don't count, and your own corrections, imported modes, workouts and
flights are not changed by it.

Timeline times are shown in the local time of the place where they happened. A
short zone name appears when it differs from the previous entry or your
device. Time zones are looked up with Apple Maps when you first view a day, so
this needs a network connection once.

A calendar date stays one day, however long it lasts. After changing time
zones, the day shows its length and route, for example 33 h · Munich → San
Diego, −9 h. A date skipped at the date line is marked as skipped. Statistics,
search and exports still group by the recorded day.

A question mark means Moves is not sure how you traveled. Tap Confirm, or
Change to pick the right mode. Your choice is kept.

Settings > Appearance > Time Zone chooses how days are shown. Automatic uses
the local time of where you were. A fixed time zone, including UTC, shows all
timeline times and day boundaries in that zone; the travel line with the day's
length stays. The setting applies to the iOS timeline.

## Flight lookup

On iPhone and iPad, **Find flight details…** on a flight can look up its flight
number with your own AeroDataBox account. Get a key from RapidAPI, API.Market or
AeroDataBox and add it in **Settings → Integrations**; it stays in this device's
Keychain. A search sends the start and end of the flight rounded to about 1 km
and its departure time to AeroDataBox through the service that issued the key.
It uses two airport searches and one departure list, and looks for departures
from three hours before the recorded start to nine hours after it. Nothing is
saved until you confirm a flight. Plans limit how far back you can search, free
plans are for non-commercial use, and this lookup does not download flight paths.

## Real flight path

On iPhone and iPad, **Load Real Flight Path…** in a flight's actions menu
replaces the drawn arc with the path the plane flew. The action appears once you
add your own FlightAware AeroAPI key in **Settings → Integrations**; the key is
checked when you save it and stays in this device's Keychain. Choose the two
airports, tap **Find Flights**, then tap your flight. A search sends the two
airport codes and a time window to FlightAware. Each search and each path counts
against your FlightAware usage.

A Personal key reaches back 10 days and is for personal use. Older flights need
a FlightAware Standard plan. The path is saved as the flight's route and syncs
and exports like a route you redraw; it is not recorded GPS. **Revert** removes
it. Your recorded points and times do not change.

If you have set the same motorized mode (car, motorcycle, train or boat) by hand
on at least two earlier trips between two places, and chose it more often than
any other mode there, new automatic trips between those places in either
direction use it. Your own edits, imports and Health workouts are never changed.

### Trips along streets and paths

Moves asks Apple Maps for directions and draws the streets and paths it returns.
Every recorded position guides the route, not only the start and the end: where
the directions miss one, that stretch is requested again through it. A stretch
without fitting directions keeps its recorded line and does not affect the rest
of the trip. Where Real Route Tracking recorded the trip, that shape stays; only
stretches without a recorded position follow the directions.
The added points are for display and never become recorded GPS.

A solid line follows recorded positions or matched streets, paths and tracks. A
dashed line joins two recorded positions at least 250 m apart where the way
between them is unknown. Flights, imported tracks, Health workout routes and
routes you drew yourself are not dashed.

## Motion history

iOS keeps motion activity for about seven days. Moves keeps a compact copy of
the activity transitions it could read, per device and day, in the same iCloud
timeline store. Repairing an older day, or a day recorded on another device,
uses that copy. Deleting a day deletes it. Without motion permission nothing is
kept, and already discarded history cannot be recovered.

### Walks without a location

When motion history shows a walk, run or ride returning to the same place
between resting fixes, Moves can save it as a motion-only trip. Walks and runs
show pedometer distance and steps when available. Without distance, the trip
shows its time and any available steps. Opening the saved trip shows its
details without drawing a route between resting fixes. Its map marks the closest
known location before and after the trip instead. A loop with a recorded
GPS path keeps that path and its measured distance.

Walks, runs and rides of about 200 m or more that no location fix recorded appear
as "location unknown". About an hour after they end, Moves saves them with the
timeline, so they stay when iOS drops its motion history after about seven days.
Until then the entry cannot be opened, edited or deleted. A recorded, imported or
Health trip at the same time replaces a saved walk you have not edited.

## Raw location fix export

**Raw Location Fixes (.csv)** exports retained OS `LocationSample` observations,
including fixes not assigned to a move. iPhone/iPad: **Settings → Export & Backup**
(selected day or all days), or a day's export context menu. Mac: **File → Export
Selected Day / Export All History → Raw Location Fixes (.csv)**.

CSV rows preserve stored coordinates, altitude, horizontal accuracy, speed, source,
installation identifier, and UTC timestamps (with Unix seconds for full stored
precision). Negative accuracy/speed values retain the system's unavailable sentinel.
With motion access, iPhone exports also include rows with `record_type` `motion`:
the activity flags and confidence, at the time each state began. iOS keeps about
seven days of this history; older rows come from the compact copy Moves kept (see
Motion history below), which has one activity per row. Mac exports contain
location rows only.

Imports, Health geometry, route matching, interpolation, and flight connectors do
not contribute rows. Export does not reconstruct discarded observations and is
independent of Route appearance. Files contain precise location history; choose
the intended save or share destination.

## Deleting old raw data

On iPhone and iPad, **Settings → Data Maintenance → Delete raw data after 30
days** (off by default) cleans up days older than 30 days, including existing
history, each time Moves is opened. The deletion syncs to all devices and cannot
be undone.

- **Deleted:** location points outside trips, motion history, and route tracking
  points that are not needed for the shape of the route (it stays within 5 m).
- **Kept:** places, trips, other points of a trip, precise locations captured by
  hand, and imported and Health routes. Days without any place or trip are left
  alone.

Cleaned days can no longer be repaired or reconstructed, and their raw export
only has the remaining points. If automatic upload to a location service is on,
a day is cleaned only after its points were uploaded.

## Pausing, stopping and interrupted imports

The import queue can pause, resume, restart or stop an import. **Stop Import**
ends it at once and keeps the routes that were already imported. An import that
was cut off, for example because iOS closed Moves, continues by itself the next
time Moves is open or gets background time. An import you paused waits until you
resume it. On iPhone and iPad, iOS can keep an import you started running after
you leave Moves and shows its progress; iOS decides whether and for how long.

## Large imports and Google Location History

Import options include **Largest file to import** (100 MB by default, 500 MB,
2 GB or no limit). Very large GeoJSON files are read as a whole and can run out
of memory. A Google Takeout `Records.json` is recognised automatically, read
piece by piece and imported month by month, so the limit does not apply to it.
Fixes less accurate than 500 m are skipped and long stays become gaps between
routes. A paused or interrupted import continues from the last finished month.
A Timeline export from the Google Maps app on your phone (`Timeline.json`, a list of
visits, activities and paths) is imported the same way. Newer Android exports
(`semanticSegments`) are not supported.

## Full database export

**Settings → Export & Backup → Export Database (.zip)** (Mac: **File → Export
Full Database…**) saves a copy of this device's SQLite database, plus the large
values stored beside it, for use with SQLite tools. It contains every record
including precise location history, is not encrypted, and does not include data
iCloud has not yet delivered to this device. Moves cannot import it again.

## Multimodal reconstruction and selected-day repair

On iPhone and iPad, **Repair Timeline → Reconstruct from Recorded Fixes…**
asks for confirmation before replaying the selected day's saved evidence. It can
replace eligible automatic movements and inferred stops and retry their derived route
matches even when leg boundaries are unchanged; it preserves captured
fixes, explicit edits, comments, imported geometry, and Health routes. It does not
request new GPS fixes or rewrite all historical days. **Fill Missing Moves** and
automatic reconstruction remain conservative around existing history.

Each day is split into stays and trips by one rule. A stay is a visit reported by
iOS, or fixes that remain at one place for ten minutes; five are enough when
motion history or the recorded speeds show that you rested. Everything between
two stays is one trip, so shorter stops belong to it. A walk of several minutes
to or from a car or bicycle is still separated. Each trip takes the transport
mode iOS reported for most of it, or else one that fits its speed. A long time
without a change of place, a visit or motion history stays empty: Moves does not
guess. Inferred stops describe observed stationary intervals, not verified venue
identities or exact arrival/departure times. Rail estimates use independent geographic evidence. During confirmed reconstruction, Moves can query map areas from OpenStreetMap via Overpass and compare accurate observations against railway tracks. Background capture uses already cached railway evidence without fetching new areas. Requests disclose the queried area to overpass-api.de; for a trip too large for one request these are small areas that roughly show its course. Timestamps and device identifiers are not sent. Unavailable or throttled services leave the trip as a drive, or keep an existing train label. Train geometry keeps the observed anchors unless Draw train trips along the tracks is on; matched points never become raw GPS data. Coarse fixes remain in the evidence but do not become precise route anchors. Signed-device mixed-mode validation is tracked in #199.

Railway evidence © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright), available under the [Open Database License](https://opendatacommons.org/licenses/odbl/1-0/). Railway geometry is used as classification evidence and, if you turn that on, to draw train trips; it is not saved as recorded GPS.

Settings > Tracking > Draw train trips along the tracks (off by default) shows
train trips along OpenStreetMap railway tracks instead of straight lines,
including older trips when you open them. Areas covering the whole course of each
train trip are sent to overpass-api.de. Where tracks are far from the recorded
positions, or a trip is too long to load, the straight line stays.
