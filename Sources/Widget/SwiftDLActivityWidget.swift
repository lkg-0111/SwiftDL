import ActivityKit
import SwiftUI
import WidgetKit

@main
struct SwiftDLWidgetBundle: WidgetBundle {
    var body: some Widget {
        DownloadWidget()
        SwiftDLActivityWidget()
    }
}

struct SwiftDLActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.attributes.fileName).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        Text(context.state.status).lineLimit(1).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(context.state.progress, format: .percent.precision(.fractionLength(0)))
                        .font(.system(size: 15, weight: .bold, design: .rounded)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75).frame(width: 46, alignment: .trailing).animation(nil, value: context.state.progress)
                }
                ProgressView(value: context.state.progress)
                    .tint(Color(red: 0.40, green: 0.31, blue: 0.94))
                HStack {
                    Text(context.state.speed).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8).animation(nil, value: context.state.speed).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    Spacer()
                    Text("SwiftDL").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                }
            }
            .padding(16)
            .activityBackgroundTint(Color(uiColor: .secondarySystemBackground))
            .activitySystemActionForegroundColor(Color(red: 0.40, green: 0.31, blue: 0.94))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(.purple)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.fileName).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.progress, format: .percent.precision(.fractionLength(0)))
                        .font(.system(size: 13, weight: .bold, design: .rounded)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75).frame(width: 46, alignment: .trailing).animation(nil, value: context.state.progress)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 6) {
                        ProgressView(value: context.state.progress).tint(.purple)
                        HStack {
                            Text(context.state.status).lineLimit(1)
                            Spacer()
                            Text(context.state.speed).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8).animation(nil, value: context.state.speed)
                        }.font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    }.padding(.top, 4)
                }
            } compactLeading: {
                Image(systemName: "arrow.down")
            } compactTrailing: {
                Text(context.state.progress, format: .percent.precision(.fractionLength(0)))
                    .font(.system(size: 12, weight: .bold, design: .rounded)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75).frame(width: 46, alignment: .trailing).animation(nil, value: context.state.progress)
            } minimal: {
                ProgressView(value: context.state.progress).progressViewStyle(.circular).frame(width: 20, height: 20)
            }
            .keylineTint(.purple)
        }
    }
}

private struct SummaryEntry: TimelineEntry {
    let date: Date
    let summary: DownloadSummary?
}

private struct SummaryProvider: TimelineProvider {
    func placeholder(in context: Context) -> SummaryEntry {
        SummaryEntry(date: Date(), summary: DownloadSummary(name: "SwiftDL.zip", progress: 0.68, speed: "2.45 MB/s", active: 1))
    }

    func entry() -> SummaryEntry {
        let now = Date()
        var snapshot = DownloadSummary.readWidgetSnapshot()
        if now.timeIntervalSince(snapshot?.updated ?? .distantPast) > 120 {
            let activities = Activity<DownloadActivityAttributes>.activities.filter {
                $0.activityState == .active && ($0.content.staleDate ?? .distantFuture) > now
            }
            if let item = activities.first {
                let state = item.content.state
                snapshot = DownloadSummary(name:item.attributes.fileName,
                    progress:min(1,max(0,state.progress)), speed:state.speed, active:activities.count)
            }
        }
        return SummaryEntry(date:now,summary:snapshot)
    }

    func getSnapshot(in context: Context, completion: @escaping (SummaryEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : entry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SummaryEntry>) -> Void) {
        let current = entry()
        var entries = [current]
        if let snapshot = current.summary, snapshot.active > 0 {
            let expiry = snapshot.updated.addingTimeInterval(120)
            if expiry > current.date { entries.append(SummaryEntry(date: expiry, summary: snapshot)) }
        }
        completion(Timeline(entries: entries, policy: .after(current.date.addingTimeInterval(current.summary == nil || (current.summary?.active ?? 0) > 0 ? 120 : 900))))
    }
}

private struct SummaryWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: SummaryEntry
    var body: some View {
        let snapshot = entry.summary ?? DownloadSummary()
        SummaryCard(value: snapshot, compact: family == .systemSmall,
                    stale: snapshot.active > 0 && entry.date.timeIntervalSince(snapshot.updated) >= 120,
                    unavailable: entry.summary == nil, allowsRefresh: true)
            .containerBackground(for: .widget) {
                LinearGradient(colors: [Color.indigo.opacity(0.16), Color(uiColor: .systemBackground)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
    }
}

private struct DownloadWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: DownloadSummary.kind, provider: SummaryProvider()) { entry in
            SummaryWidgetView(entry: entry)
        }
        .configurationDisplayName(NSLocalizedString("Download overview", comment: ""))
        .description(NSLocalizedString("Track progress, total speed and task counts. Tap to open SwiftDL.", comment: ""))
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
