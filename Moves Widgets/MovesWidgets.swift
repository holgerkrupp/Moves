import AppIntents
import SwiftUI
import WidgetKit

@main
struct MovesWidgets: WidgetBundle {
    var body: some Widget {
        MovesTodayWidget()
        #if !targetEnvironment(macCatalyst)
        MovesRouteTrackingLiveActivityWidget()
        #endif
    }
}

struct MovesTodayConfigurationIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Configure Moves Today"
    static let description = IntentDescription("Choose the period, background and how much transport detail the widget shows.")

    @Parameter(title: "Show transport breakdown", default: true)
    var showsTransportBreakdown: Bool

    @Parameter(title: "Period", default: .today)
    var period: MovesWidgetPeriod

    @Parameter(title: "Background", default: .green)
    var backgroundStyle: MovesWidgetBackgroundStyle

    static var parameterSummary: some ParameterSummary {
        Summary("Show \(\.$period) with transport breakdown: \(\.$showsTransportBreakdown)") {
            \.$backgroundStyle
        }
    }
}

struct MovesAppIntentWidgetProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> MovesWidgetEntry {
        MovesWidgetEntry(date: .now, snapshot: .placeholder)
    }

    func snapshot(
        for configuration: MovesTodayConfigurationIntent,
        in context: Context
    ) async -> MovesWidgetEntry {
        await makeEntry(for: configuration, in: context)
    }

    func timeline(
        for configuration: MovesTodayConfigurationIntent,
        in context: Context
    ) async -> Timeline<MovesWidgetEntry> {
        let entry = await makeEntry(for: configuration, in: context)
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 20, to: .now)
            ?? .now.addingTimeInterval(20 * 60)
        return Timeline(entries: [entry], policy: .after(nextRefresh))
    }

    private func makeEntry(
        for configuration: MovesTodayConfigurationIntent,
        in context: Context
    ) async -> MovesWidgetEntry {
        let snapshot = TimelineWidgetSnapshotStore.load(period: configuration.period.rawValue)
        var background = MovesWidgetBackgroundSpec(style: configuration.backgroundStyle)

        #if os(iOS)
        let isMapFamily = context.family == .systemSmall
            || context.family == .systemMedium
            || context.family == .systemLarge
            || context.family == .systemExtraLarge
        if configuration.backgroundStyle != .green, isMapFamily, !context.isPreview {
            background.mapImageData = await MovesWidgetMapRenderer.pngData(
                segments: snapshot.routeSegments ?? [],
                size: context.displaySize,
                whiteRoute: configuration.backgroundStyle == .tintedMap
            )
        }
        #endif

        return MovesWidgetEntry(
            date: .now,
            snapshot: snapshot,
            showsTransportBreakdown: configuration.showsTransportBreakdown,
            background: background
        )
    }
}

struct MovesTodayWidget: Widget {
    let kind = "MovesTodayWidget"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: kind,
            intent: MovesTodayConfigurationIntent.self,
            provider: MovesAppIntentWidgetProvider()
        ) { entry in
            MovesWidgetRootView(entry: entry)
                .widgetURL(URL(string: "moves://today"))
        }
        .configurationDisplayName("Moves Today")
        .description("Shows move distance, transport split, and visited locations.")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .systemLarge,
            .systemExtraLarge,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline
        ])
    }
}
