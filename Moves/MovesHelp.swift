import Foundation
import ESADesignKit
import SwiftUI

/// Shared, offline help content used by the iOS Documentation hub and macOS Moves Help.
/// Keep feature claims and navigation labels in sync with the user guide inventory.
enum MovesHelpTopic: String, CaseIterable, Identifiable, Hashable {
    case startHere
    case timeline
    case tracking
    case places
    case routes
    case searchAndStatistics
    case importing
    case exportAndBackup
    case sync
    case integrationsAndPrivacy
    case widgetsAndWatch
    case troubleshooting

    var id: String { rawValue }

    var title: String {
        let key: String = switch self {
        case .startHere: "Start Here"
        case .timeline: "Your Timeline"
        case .tracking: "Tracking & Battery"
        case .places: "Places & Regular Places"
        case .routes: "Routes & Move Mapping"
        case .searchAndStatistics: "Search, Statistics & Connections"
        case .importing: "Importing Data"
        case .exportAndBackup: "Export, Backup & Sharing"
        case .sync: "iCloud Sync & Multiple Devices"
        case .integrationsAndPrivacy: "Integrations & Privacy"
        case .widgetsAndWatch: "Widgets, Shortcuts & Apple Watch"
        case .troubleshooting: "Troubleshooting & FAQ"
        }
        return localizedHelp(key)
    }

    var subtitle: String {
        let key: String = switch self {
        case .startHere: "A quick introduction to your location timeline."
        case .timeline: "Browse days, understand records, and make changes."
        case .tracking: "Choose how Moves records places and detailed routes."
        case .places: "Label visits and recognize places you return to."
        case .routes: "Understand route display, matching, and transport colors."
        case .searchAndStatistics: "Find visits and understand travel connections."
        case .importing: "Bring route files and supported workout routes into Moves."
        case .exportAndBackup: "Share selected data or keep a separate backup."
        case .sync: "Understand private iCloud sync and device roles."
        case .integrationsAndPrivacy: "Control external uploads and protect location data."
        case .widgetsAndWatch: "Use supported shortcuts, widgets, and Watch features."
        case .troubleshooting: "Common causes and safe recovery steps."
        }
        return localizedHelp(key)
    }

    var systemImage: String {
        switch self {
        case .startHere: "hand.wave"
        case .timeline: "calendar.day.timeline.left"
        case .tracking: "location.circle"
        case .places: "mappin.and.ellipse"
        case .routes: "point.topleft.down.curvedto.point.bottomright.up"
        case .searchAndStatistics: "chart.xyaxis.line"
        case .importing: "square.and.arrow.down"
        case .exportAndBackup: "square.and.arrow.up"
        case .sync: "icloud"
        case .integrationsAndPrivacy: "lock.shield"
        case .widgetsAndWatch: "applewatch"
        case .troubleshooting: "questionmark.circle"
        }
    }

    var searchTerms: String {
        let content = sections.flatMap { [$0.title] + $0.paragraphs + $0.bullets }
        let mapping = includesMoveMapping
            ? TransportMode.allCases.map { "\($0.title) \(MovesHelpMappingRule.text(for: $0))" }
            : []
        return ([title, subtitle] + content + mapping).joined(separator: " ")
    }

    var includesMoveMapping: Bool { self == .routes }

    var sections: [MovesHelpSection] {
        switch self {
        case .startHere:
            [
                .init("What Moves records", paragraphs: [
                    "Moves builds a timeline from recorded visits and the movement between them. Your history appears by day, with a map and details for each place and move.",
                    "Location tracking happens on iPhone. The Mac app is for browsing, managing, importing, and exporting timeline data; it does not record your location."
                ]),
                .init("First steps", bullets: [
                    "On iPhone, allow the location access requested by Moves if you want background visit recording. Keep Background App Refresh and Location Services available to iOS.",
                    "Open the timeline and select a day to inspect its places and moves. New or sparse location observations may take time to appear.",
                    "Open Settings to configure Regular Places, tracking, integrations, import, and export. iCloud sync is separate from location recording."
                ]),
                .init("What to expect", paragraphs: [
                    "Moves uses system location services. iOS can delay or omit background observations, so a timeline may have gaps or estimated movement. Precise route tracking is available for a limited active session and uses more battery."
                ])
            ]
        case .timeline:
            [
                .init("Browse a day", bullets: [
                    "Use the date control to move to another day; the timeline shows visits and move segments in time order.",
                    "Select a visit or move to inspect its details. Depending on the record, you can edit its label, transport mode, comments, or route details.",
                    "Use Search or Statistics to find a place or connection, then open the relevant day to inspect the records."
                ]),
                .init("Visits and moves", paragraphs: [
                    "A visit represents time associated with a place. A move represents travel between places. Sparse system observations are not exact departure or arrival times, so inferred move timing can be approximate.",
                    "Moves splits a day into stays and trips. A stay is a visit reported by the system, or ten minutes at one place; five are enough when motion history or the recorded speeds show that you rested. Everything between two stays is one trip, including shorter stops. When a long time has neither a change of place nor motion history, the timeline stays empty instead of guessing.",
                    "If a visit is still open when a later trip clearly starts there, Moves closes it at the start of that trip and shows it as an approximate stay. A departure reported later by the system replaces the estimate. Transport estimates weigh the recorded motion activity, so a few slow or stopped location fixes do not turn a bicycle ride into a walk.",
                    "A trip is not labelled as walking or running when accurate location fixes show sustained movement faster than a person on foot.",
                    "A walk of several minutes to or from a car or bicycle can appear as its own trip when motion history shows it and a location fix was recorded near the changeover.",
                    "When motion history shows a walk, run or ride that returned to the same place without recording a route, Moves can save a motion-only trip. For walks and runs it shows the distance and steps measured by the pedometer when available. You can open the saved trip. It has no recorded route, so its map marks the closest known location before and after it instead.",
                    "Walks, runs and rides of about 200 m or more that motion history shows but no location fix recorded appear as “location unknown”. About an hour after they end, Moves saves them with the timeline, so they stay when iOS drops its motion history after about seven days. Then you can open, edit and delete them. A recorded trip at the same time replaces them.",
                    "Only trips whose fixes lie on railway tracks are identified as train rides. Reconstruct from Recorded Fixes loads the tracks from OpenStreetMap: the area around a trip, or for a long one small areas around some of its positions. A trip that also follows the driving route from Apple Maps, which receives its start and end, is shown as a drive. A saved train label stays when the tracks cannot be loaded.",
                    "A trip is a flight when it covers more than 1,000 km, when only an aircraft could connect two of its recorded fixes in time, or when fixes keep showing the speed of an aircraft.",
                    "If you have set the same motorized transport mode by hand on at least two earlier trips between two places, and chose it more often than any other mode, new automatic trips between those places use it.",
                    "On iPhone and iPad, a flight’s details can look up its flight number with your own AeroDataBox key, entered in Settings → Integrations. A search sends the approximate start and end of the flight and its departure time to AeroDataBox. Nothing is saved until you confirm a flight.",
                    "On iPhone and iPad, Load Real Flight Path… in a flight’s actions menu replaces the drawn arc with the path the plane flew. It appears once you add your own FlightAware AeroAPI key in Settings → Integrations. A search sends the two airport codes and a time window to FlightAware. A Personal key reaches back 10 days; older flights need a FlightAware Standard plan. Revert removes the path again.",
                    "Settings > Tracking > Check railway tracks automatically (off by default) compares newly recorded trips with OpenStreetMap railway tracks. The areas around those trips are sent to overpass-api.de; for a long trip these are small areas that roughly show its course. Timestamps and device identifiers are not sent.",
                    "The first time a trip could be compared with railway tracks, the timeline asks once whether to recognize train rides. Allow turns on both railway settings; Not Now leaves them off.",
                    "Settings > Tracking > Draw train trips along the tracks (off by default) shows train trips along OpenStreetMap railway tracks instead of straight lines, including older trips when you open them. Areas covering the whole course of each train trip are sent to overpass-api.de. Where tracks are far from the recorded positions, or a trip is too long to load, the straight line stays. Your recorded positions are not changed.",
                    "If Moves notices a CarPlay or car audio connection while recording your location, it treats that trip as a car ride rather than a train. Bluetooth headphones don't count, and your own corrections, imported modes, workouts and flights are not changed by it.",
                    "Timeline times are shown in the local time of the place where they happened. A short zone name appears when it differs from the previous entry or your device. Time zones are looked up with Apple Maps when you first view a day, so this needs a network connection once.",
                    "A calendar date stays one day, however long it lasts. After changing time zones, the day shows its length and route, for example 33 h · Munich → San Diego, −9 h. A date skipped at the date line is marked as skipped. Statistics, search and exports still group by the recorded day.",
                    "Settings > Appearance > Time Zone chooses how days are shown. Automatic uses the local time of where you were. A fixed time zone, including UTC, shows all timeline times and day boundaries in that zone.",
                    "A question mark means Moves is not sure how you traveled. Tap Confirm, or Change to pick the right mode. Your choice is kept.",
                    "Appearance settings can show raw operating-system location fixes or reconstructed routes. Raw fixes are observations. Reconstructed routes can connect distinct captured fixes when no move exists; the path between sparse fixes is an estimate, not recorded GPS."
                ]),
                .init("Correcting a timeline", bullets: [
                    "Edit the affected record when you know its correct label or transport mode.",
                    "Use Repair Timeline → Fill Missing Moves to add supported movements from saved fixes and visits. Automatic filling uses available evidence as fixes arrive.",
                    "If an automatic journey was interpreted incorrectly, open that day and choose Repair Timeline → Reconstruct from Recorded Fixes, then confirm. This re-evaluates only that day's inferred history, clears eligible derived route matches so matching runs again, preserves original fixes and protected records, and does not start GPS recording. Manual edits, comments, imported routes, and Health routes are preserved. Transport estimates reuse the September 2026 classifier separately for each movement. Stops and transport types remain approximate where observations or historical motion evidence are insufficient.",
                    "Deleted records can generally be restored immediately with Undo where that action is offered. Data Maintenance includes deduplication with an undo snapshot."
                ])
            ]
        case .tracking:
            [
                .init("Background place recording", paragraphs: [
                    "Moves listens for location changes and visits provided by iOS. With Always location access and automatic route tracking enabled, Moves keeps a lower-accuracy listener available after long stops so iOS can report shorter departures.",
                    "Allow the location permissions requested by iOS and keep Location Services enabled. iOS controls when background updates are delivered; Moves cannot guarantee a point at every moment."
                ]),
                .init("Real Route Tracking", bullets: [
                    "Start a route-tracking session from the Tracking controls when you need a detailed path for a trip.",
                    "The session records more frequent GPS locations and uses more battery. It is time-limited; use the status shown in Moves, Live Activity, or Watch when available to check whether it is active.",
                    "Optionally, \"Start when I start moving\" (Settings → Tracking → Route Tracking, on by default) starts a 30-minute session when motion activity shows about 30 seconds of walking, running, cycling or driving. Reliable location fixes can also start a session when they show sustained walking or driving speed. The session can continue while the trip lasts. iOS controls when updates arrive, so the first minutes can be missing. After you turn a session off, Moves waits 30 minutes before starting another by itself.",
                    "With automatic gap filling enabled, the timeline can update about every two minutes while new iPhone route fixes arrive. When you stop or the session ends, Moves uses the final saved fixes for the days recorded. iOS may defer these updates in the background.",
                    "To inspect what iOS actually delivered, choose Show Raw Location Fixes from the toolbar (More menu on iPhone). Each fix appears as an unconnected dot on the map; it is the same as Settings → Route display → Raw OS Location Fixes.",
                    "Stop tracking when the trip ends. The saved route retains its recorded GPS geometry."
                ]),
                .init("Gaps and estimates", paragraphs: [
                    "Moves can estimate a move between consecutive visits when automatic gap filling is enabled. An estimated route or transport mode is not the same as a continuous GPS recording."
                ])
            ]
        case .places:
            [
                .init("Visit labels", paragraphs: [
                    "A visit can have a label for that occurrence. A Regular Place is a saved named area, such as Home or Work, that can match visits within its radius."
                ]),
                .init("Manage Regular Places", bullets: [
                    "Open Settings → Regular Places to review, add, edit, or remove saved places.",
                    "You can also create or edit a Regular Place from a visit’s place details where that action is available.",
                    "The radius controls how close a visit must be to match. Nearby or overlapping saved areas can make a match ambiguous; review the visit label after changing definitions.",
                    "Moves checks saved areas locally before looking up an address. Supported inferred stays can acquire or refresh a Regular Place name when repaired; broad or ambiguous observations may remain unnamed. Other stays that Moves worked out from recorded positions get the address Apple Maps returns for their coordinates, as visits do; without one they show their coordinates. Your manual visit labels and deliberate assignments are preserved.",
                    "On iPhone and iPad, Repair Timeline → Reconstruct from Recorded Fixes can recheck inferred stays for the selected day. A Regular Place name on a movement endpoint or latest observation describes that location; it does not create a visit."
                ]),
                .init("Places nearby", paragraphs: [
                    "On iPhone and iPad, a stay of 10 minutes or more can show a point of interest from Apple Maps in the timeline, or “Near …” when several places are plausible. To find it, Moves sends the coordinates of the stay to Apple Maps and caches the answer on this device. Visits you labelled and stays at your Regular Places are not looked up. The suggestion is not saved as the visit’s name.",
                    "A visit that has no name and lies on the grounds of an airport in Moves’ built-in list is titled with the airport’s name instead of coordinates. This needs no network.",
                    "To name a visit after a place, open its place details and tap Nearby places. Moves then asks Apple Maps for the closest places around the visit; tapping one sets it as this visit’s label, which you can change or undo like any other label."
                ]),
                .init("Other visits here", paragraphs: [
                    "The place detail screen can show other visits associated with the same place, helping you compare dates and correct labels. Changing a saved place definition may affect how visits are recognized."
                ])
            ]
        case .routes:
            [
                .init("Route sources", paragraphs: [
                    "A route on the map can come from recorded GPS, an imported track, or a route inferred from map directions. Map matching changes display geometry; it does not turn inferred connector points into recorded location samples.",
                    "Manual choices, imported declared modes, Health workout modes, and detailed recorded tracks are retained. A flight connector between endpoints is inferred display geometry, not recorded GPS."
                ]),
                .init("Move Mapping", paragraphs: [
                    "The transport mode controls whether Moves asks MapKit for matching directions and which route color appears. The mode rules and map colors below are generated from the app’s transport modes and palette.",
                    "A solid line follows recorded positions or matched streets, paths and tracks. A dashed line joins two recorded positions where the way between them is unknown.",
                    "A route that cannot be matched keeps its recorded coordinates when available. Network or routing failures do not prove that no terrestrial route exists.",
                    "Reconstruct from Recorded Fixes can compare accurate observations with OpenStreetMap railway tracks. It loads map areas via Overpass only during confirmed reconstruction; background capture uses cached data without requesting more areas. Coarse or few fixes and unavailable services can leave the mode provisional.",
                    "Railway evidence: © OpenStreetMap contributors, available under the Open Database License (ODbL). https://www.openstreetmap.org/copyright. Area requests disclose the queried region to overpass-api.de; for a long trip these are small areas that roughly show its course. Timestamps and device identifiers are not sent."
                ]),
                .init("Imported routes", paragraphs: [
                    "Import mapping choices apply to incoming route files: automatic mode inference, one selected transport mode, or raw GPS data. This is separate from matching an inferred move on a map.",
                    "Use Appearance settings to choose raw operating-system fixes or reconstructed route display."
                ])
            ]
        case .searchAndStatistics:
            [
                .init("Search visits", paragraphs: [
                    "Search visits by place name, note, or date using the Search screen. Open a result to see the visit, then choose Open in Timeline to go to its day. You can also touch and hold a visit in the results."
                ]),
                .init("Statistics and connections", paragraphs: [
                    "Statistics summarize the visits and moves currently in your timeline. Connections describe travel between places; direct connections and connections with intermediate stops are different results.",
                    "Missing observations, incomplete history, and estimated moves can affect totals and connection counts. Treat statistics as a summary of recorded data, not a complete account of every trip."
                ]),
                .init("Share a result", paragraphs: [
                    "Use Create & Share to choose a supported map or statistics design and time span. Review the selected period before sharing because location and place names can be sensitive.",
                    "Share images with maps always show the complete route, up to the whole world. When your places are far apart, Busiest Areas adds a collage of close-up maps of the areas you visited most."
                ])
            ]
        case .importing:
            [
                .init("Route files", paragraphs: [
                    "Moves supports GPX, TCX, KML, GeoJSON, and JSON route data. The file picker and share sheet show which files the current platform can open."
                ]),
                .init("Choose import options", bullets: [
                    "Automatic mapping infers a mode from route metadata and geometry; a dedicated mode applies your selection; Raw keeps the original points without route matching.",
                    "When times overlap existing data, choose whether to keep existing data, skip dates that already have data, expand around existing ranges, or overwrite overlapping ranges.",
                    "Review the import queue to monitor progress and pause, resume, retry, or inspect failed work where available. Already committed files remain when a later file fails.",
                    "Stop Import ends an import and keeps the routes that were already imported. An import that was cut off continues by itself when Moves runs again; one you paused waits until you resume it. On iPhone and iPad, iOS can keep an import running after you leave Moves."
                ]),
                .init("Large files and Google Location History", bullets: [
                    "Use “Largest file to import” in the import options to allow files larger than 100 MB. Very large GeoJSON files can run out of memory.",
                    "A Google Takeout Records.json file is read piece by piece and imported month by month, whatever its size. A paused or interrupted import continues from the last finished month. A Timeline export from the Google Maps app on your phone (Timeline.json) is imported the same way. Newer Android exports (semanticSegments) are not supported."
                ]),
                .init("Other route sources", paragraphs: [
                    "Health workout route import and automatic watch-folder imports are available on supported devices and configurations. Follow the permission and folder controls shown in Settings → Import."
                ])
            ]
        case .exportAndBackup:
            [
                .init("Export timeline data", bullets: [
                    "From Export & Backup, export the selected day or all history in a supported format such as GPX, GeoJSON, or CSV.",
                    "Choose Raw Location Fixes (.csv) for captured OS observations, including fixes without moves. On iPhone and iPad use Settings → Export & Backup; on Mac use File → Export Selected Day or Export All History. The file includes original coordinates, UTC and Unix timestamps, accuracy, altitude, speed, source, and installation identifiers. Imported geometry, matched routes, and inferred connectors are excluded. Negative accuracy or speed means unavailable. This exports the fixes retained by Moves, not an unfiltered iOS location log. With motion access, iPhone exports also contain rows with the motion activity and confidence reported by iOS. iOS discards its history after about seven days, so Moves keeps a compact copy with your timeline, syncs it through iCloud, and uses it when you repair an older day. Deleting a day deletes its copy. History that iOS had already discarded cannot be recovered.",
                    "Individual places and moves may also offer export or sharing actions in their detail or context menus.",
                    "Export Database (.zip), or File → Export Full Database on Mac, saves a copy of this device’s SQLite database with every record. It is not encrypted and cannot be imported back into Moves.",
                    "Available fields vary by format. Exported files can contain precise location and time data; choose a private destination and share them deliberately."
                ]),
                .init("Backup is separate from sync", paragraphs: [
                    "A manual export or scheduled iCloud Drive backup is a separate file copy. iCloud sync keeps app data available across devices and does not create an independently browsable backup file.",
                    "Settings → Export & Backup controls the daily backup option, format, and folder organization. Verify that a backup file was created before relying on it."
                ]),
                .init("Sharing", paragraphs: [
                    "Shared maps and statistics can include routes, dates, or place labels depending on the selected design. Check the preview and time span before sending or publishing."
                ])
            ]
        case .sync:
            [
                .init("Private iCloud data", paragraphs: [
                    "Moves stores timeline data locally and can synchronize it through your private iCloud container when iCloud is available and enabled. Sync is asynchronous; updates may take time to reach another device.",
                    "The Mac app is for browsing and managing synchronized data. Use the iPhone as the device that records location. Sync does not guarantee that iOS will deliver background location updates."
                ]),
                .init("Sync status and diagnostics", paragraphs: [
                    "Settings → Status shows recent successful imports and exports for this device. A system deferral means pending changes may still be waiting to upload; a later successful export clears the active warning while the event remains in the local diagnostic history.",
                    "Refresh Diagnostics updates the local snapshot and event view. CloudKit schedules synchronization automatically, so this action does not force an upload. Copy Diagnostics provides local counts, timestamps, stable record IDs, and privacy-safe error details for troubleshooting."
                ]),
                .init("Check sync status", bullets: [
                    "Open the Status card or Settings → Tracking to review sync and diagnostics information.",
                    "Keep the devices signed in to the expected Apple Account and connected to iCloud. Allow time for queued changes to upload and download.",
                    "Choose one device for location recording to avoid confusing gaps; other devices can browse the shared timeline."
                ]),
                .init("What sync does not do", paragraphs: [
                    "A local export, backup file, or upload to an external location service is a separate action. Do not assume these copies are synchronized or automatically refreshed."
                ])
            ]
        case .integrationsAndPrivacy:
            [
                .init("External location services", paragraphs: [
                    "Moves can upload location data to configured services including Dawarich, Reitti, GeoPulse, OwnTracks Recorder, and Traccar. Availability and setup vary by service. Open Settings → Integrations to see current options and enable each destination.",
                    "An integration sends data outside Moves and your private iCloud container. Review the destination, server address, and credentials before enabling uploads. Existing history may require a separate upload action."
                ]),
                .init("Credentials and permissions", paragraphs: [
                    "Integration credentials are stored for use by the app and are not part of a shared help page or export. Grant location, Health, or file access only for the features you choose to use.",
                    "Imported files and exported files are handled by the file destination you select. Removing an integration does not delete data already sent to that service."
                ]),
                .init("Before sharing", paragraphs: [
                    "Location history can reveal home, work, routines, and travel. Check dates, map coverage, place names, and recipient permissions before sharing an export or image."
                ])
            ]
        case .widgetsAndWatch:
            [
                .init("Widgets and Shortcuts", paragraphs: [
                    "Moves provides supported widgets and App Intents on compatible Apple platforms. Add a widget from the system widget gallery or find Moves actions in Shortcuts; the actions offered depend on the device and installed app version.",
                    "Edit the Moves Today widget to choose its period (today, this week, this month, this year, or all time) and a green, map, or green-tinted map background. The widget refreshes from the app when Moves opens or leaves the foreground, so open Moves once to update it. The map styles draw the period\u{2019}s tracks on iPhone home screen widgets and fall back to green when no track has been recorded in that period.",
                    "Available actions can include tracking controls, status, timeline summaries, and export. Check the Shortcuts action description before running an action that changes tracking or creates a file."
                ]),
                .init("Apple Watch", paragraphs: [
                    "The Watch app and complications provide supported recording and status controls when installed and paired. iPhone and Watch behavior can differ; use the status shown on the device that is recording to confirm a session."
                ]),
                .init("Platform availability", paragraphs: [
                    "iPhone handles location recording. Mac provides timeline browsing, route-file import, and data export. Widgets, Live Activity, and Watch controls appear only on supported devices and OS versions."
                ])
            ]
        case .troubleshooting:
            [
                .init("A visit or move is missing", bullets: [
                    "Check Location Services and the permissions granted to Moves. iOS may delay or omit background observations, especially after force-quitting or restricting background activity.",
                    "Review nearby days and the raw-fix display in Appearance to see whether observations exist without a reconstructed route.",
                    "If two visits have no move between them, check whether automatic gap filling is enabled. Estimates may still be incomplete."
                ]),
                .init("A route looks straight or the mode is wrong", bullets: [
                    "A straight connector can be inferred display geometry, particularly for flights or when detailed route points are unavailable.",
                    "Check the move’s transport mode and recorded-route details. Manual and imported metadata can take priority over inferred matching.",
                    "Map directions depend on network availability and returned routing data. A temporary routing failure can leave recorded geometry in place."
                ]),
                .init("Import, sync, or battery issue", bullets: [
                    "For imports, open the queue and retry a failed item after checking the file and selected import options.",
                    "For sync delays, check Settings → Status for recent import/export times and refresh diagnostics after allowing iCloud time to process changes. Avoid deleting data to resolve a temporary delay.",
                    "Detailed GPS route tracking uses more battery than background place recording. Stop an active route session when it is no longer needed."
                ]),
                .init("Deleting old raw data", paragraphs: [
                    "On iPhone and iPad, Settings → Data Maintenance → Delete raw data after 30 days is off by default. When it is on, Moves removes location points outside trips, surplus route tracking points and motion history from days older than 30 days, on all devices that sync with iCloud. Places, trips, imported and Health routes stay, and recorded routes keep their shape. This cannot be undone, and those days can no longer be reconstructed. Export the raw location fixes first if you want to keep them."
                ]),
                .init("Safe maintenance", paragraphs: [
                    "Use Data Maintenance only after reviewing its description. Historical deduplication creates an undo snapshot; keep that snapshot available until you have confirmed the timeline."
                ])
            ]
        }
    }
}

struct MovesHelpSection: Identifiable {
    let title: String
    let paragraphs: [String]
    let bullets: [String]
    var id: String { title }

    init(_ title: String, paragraphs: [String] = [], bullets: [String] = []) {
        self.title = localizedHelp(title)
        self.paragraphs = paragraphs.map(localizedHelp)
        self.bullets = bullets.map(localizedHelp)
    }
}

struct MovesHelpIndexView: View {
    @State private var searchText = ""

    private var topics: [MovesHelpTopic] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return MovesHelpTopic.allCases }
        return MovesHelpTopic.allCases.filter { $0.searchTerms.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            ForEach(topics) { topic in
                NavigationLink {
                    MovesHelpTopicView(topic: topic)
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(topic.title).font(.headline).accessibilityAddTraits(.isHeader)
                            Text(topic.subtitle).font(.subheadline).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3)
                    } icon: {
                        Image(systemName: topic.systemImage)
                            .foregroundStyle(MovesPalette.transport(topic == .routes ? .train : .unknown))
                    }
                }
                .accessibilityHint(topic.subtitle)
            }
        }
 #if os(iOS)
        .listStyle(.insetGrouped)
 #else
        .listStyle(.sidebar)
 #endif
        .searchable(text: $searchText)
        .navigationTitle("Documentation")
 #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
 #endif
    }
}

struct MovesHelpTopicView: View {
    let topic: MovesHelpTopic

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(topic.sections) { section in
                    MovesHelpCard(title: section.title) {
                        ForEach(section.paragraphs, id: \.self) { paragraph in
                            Text(localizedHelp(paragraph)).helpBodyText()
                        }
                        if !section.bullets.isEmpty {
                            VStack(alignment: .leading, spacing: 9) {
                                ForEach(Array(section.bullets.enumerated()), id: \.offset) { index, bullet in
                                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                                        Text(verbatim: "\(index + 1).")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                        Text(localizedHelp(bullet)).helpBodyText()
                                    }
                                }
                            }
                        }
                    }
                }
                if topic.includesMoveMapping {
                    MovesHelpMappingGuideView()
                    Link("© OpenStreetMap contributors · ODbL", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                        .font(.footnote)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 18)
        }
        .background(.background)
        .navigationTitle(topic.title)
 #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
 #endif
    }
}

struct MovesHelpMappingGuideView: View {
    private var modes: [TransportMode] { TransportMode.allCases }

    var body: some View {
        MovesHelpCard(title: localizedHelp("Move Mapping by transport mode")) {
            Text(localizedHelp("Moves chooses whether and how a recorded route is matched to map directions based on the selected transport mode."))
                .helpBodyText()
            ForEach(modes, id: \.rawValue) { mode in
                VStack(alignment: .leading, spacing: 8) {
                    Label(mode.title, systemImage: mode.symbolName)
                        .font(.subheadline.weight(.semibold))
                    Text(MovesHelpMappingRule.text(for: mode)).helpBodyText()
                    mappingColor(localizedHelp("Route color"), color: MovesPalette.transport(mode))
                }
                .padding(.vertical, 5)
                Divider()
            }
            Text(localizedHelp("Manual routes and imported route geometry are preserved. Real route tracking and Health workout tracks keep their recorded GPS. Colors always follow the transport mode, however a route was recorded. A live recording uses the route-tracking color until it becomes a move."))
                .helpBodyText()
            mappingColor(localizedHelp("Live recording"), color: MovesPalette.routeTracking)
            Text(localizedHelp("Timeline icons and every map use the same color for a move."))
                .helpBodyText()
            Text(localizedHelp("Flight connectors are inferred display geometry between endpoints. They are not saved as recorded GPS points."))
                .helpBodyText()
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func mappingColor(_ title: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 10, height: 10)
                .overlay(Circle().stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private enum MovesHelpMappingRule {
    static func text(for mode: TransportMode) -> String {
        let key: String = switch mode {
        case .stationary: "No network matching; recorded coordinates are shown when available."
        case .walking, .running: "Follow Apple Maps walking directions through every recorded position. In a walk with route tracking, only stretches without recorded positions follow them. A stretch without a fitting way keeps the recorded line."
        case .swimming: "No network matching; keep the recorded GPS route."
        case .cycling: "Follow cycling directions through every recorded position, or walking directions where there are none. A stretch without a fitting way keeps the recorded line."
        case .automotive, .motorcycle: "Follow driving directions through every recorded position, or walking directions where roads do not reach. A stretch without a fitting road keeps the recorded line."
        case .train: "Keep the recorded positions. With Draw train trips along the tracks turned on, follow mapped OpenStreetMap tracks instead. Driving routes are never substituted for rail."
        case .plane: "Use an inferred curved connector between endpoints when no detailed recorded route is available. The connector is display geometry, not recorded GPS."
        case .boat: "No road or transit matching; keep the recorded route."
        case .unknown: "No network matching; recorded coordinates are shown when available."
        }
        return localizedHelp(key)
    }
}

private struct MovesHelpCard<Content: View>: View {
    let title: String
    let content: Content

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(localizedHelp(title)).font(.headline).accessibilityAddTraits(.isHeader)
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.quaternary, lineWidth: 1))
    }
}

private extension View {
    func helpBodyText() -> some View {
        self.font(.body)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private func localizedHelp(_ key: String) -> String {
    String(localized: String.LocalizationValue(key), comment: "Moves in-app help")
}
