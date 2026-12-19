import SwiftUI
import AppIntents
import WidgetKit

struct RefreshDownloadSummary: AppIntent {
    static var title: LocalizedStringResource { "Refresh download progress" }
    static var isDiscoverable: Bool { false }

    func perform() async throws -> some IntentResult {
        WidgetCenter.shared.reloadTimelines(ofKind: DownloadSummary.kind)
        return .result()
    }
}

struct DownloadSummary: Codable, Sendable {
    static let kind = "SwiftDL.DownloadSummary"
    static let originalGroup = "group.app.swiftdl.Downloader"

    // A signing tool may append a team-specific suffix. Treat the profile
    // only as a source of names. The OS must grant access to the container.
    static func candidates(_ groups: [String], appID: String) -> [String] {
        let mapped = groups.filter { name in
            guard name.hasPrefix("group."), !name.contains("*") else { return false }
            let clean = name.lowercased()
            let root = originalGroup.lowercased()
            return clean == "group." + appID.lowercased() || clean == root ||
                clean.hasPrefix(root + ".") || clean.hasPrefix(root + "-") ||
                clean.hasSuffix(".app.swiftdl.downloader") ||
                clean.hasSuffix("." + appID.lowercased())
        }.sorted()
        return [originalGroup] + mapped.filter { $0 != originalGroup }
    }

    static func profileGroups(_ bundle: URL) -> [String]? {
        let profile = bundle.appendingPathComponent("embedded.mobileprovision")
        guard let data = try? Data(contentsOf:profile),
              let start = data.range(of:Data("<plist".utf8))?.lowerBound,
              let end = data.range(of:Data("</plist>".utf8),in:start..<data.endIndex)?.upperBound,
              let plist = try? PropertyListSerialization.propertyList(from:data[start..<end],format:nil) as? [String:Any],
              let permissions = plist["Entitlements"] as? [String:Any]
        else { return nil }
        return permissions["com.apple.security.application-groups"] as? [String] ?? []
    }

    static let groupNames: [String] = {
        let app = Bundle.main.bundleURL.pathExtension == "appex"
            ? Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            : Bundle.main.bundleURL
        let identifier = Bundle(url:app)?.bundleIdentifier ?? "app.swiftdl.Downloader"
        let widget = app.appendingPathComponent("PlugIns/SwiftDLWidget.appex")
        let hostGroups = profileGroups(app)
        let widgetGroups = profileGroups(widget)
        let common = Set(hostGroups ?? widgetGroups ?? []).intersection(widgetGroups ?? hostGroups ?? [])
        let ranked = candidates(Array(common),appID:identifier)
        let first = ranked.filter { common.contains($0) }
        let others = candidates((hostGroups ?? []) + (widgetGroups ?? []) + ["group." + identifier],appID:identifier)
        return first + Set(others).subtracting(first).sorted()
    }()

    static var location: URL? {
        for group in groupNames {
            if let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:group) {
                return root.appendingPathComponent("summary.json")
            }
        }
        return nil
    }

    static func readWidgetSnapshot() -> DownloadSummary? {
        guard let file = location, let data = try? Data(contentsOf:file),
              let snapshot = try? JSONDecoder().decode(Self.self,from:data) else { return nil }
        // Only the widget acknowledges a successful decode.
        try? Data().write(to:receipt(file),options:.atomic)
        return snapshot
    }

    static func receipt(_ file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent("widget-read")
    }

    var updated = Date()
    var name: String?
    var progress: Double?
    var speed: String = ""
    var active = 0
    var paused = 0
    var completed = 0

    var status: String {
        if active > 0 { return String(format: NSLocalizedString("Active: %1$@", comment: ""), String(describing: active)) }
        if paused > 0 { return String(format: NSLocalizedString("Paused: %1$@", comment: ""), String(describing: paused)) }
        return completed > 0 ? NSLocalizedString("Download complete", comment: "") : NSLocalizedString("No tasks", comment: "")
    }
}

struct SummaryCard: View {
    let value: DownloadSummary
    let compact: Bool
    var stale = false
    var unavailable = false
    var allowsRefresh = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("SwiftDL", systemImage: "arrow.down.circle.fill")
                    .font(.subheadline.bold()).foregroundStyle(.indigo)
                Spacer()
                if allowsRefresh {
                    Button(intent: RefreshDownloadSummary()) {
                        Image(systemName: "arrow.clockwise").frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain).foregroundStyle(.indigo)
                    .accessibilityLabel("Refresh download progress")
                } else if !compact && !unavailable {
                    Text(value.updated, style: .time).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 14) {
                if !compact {
                    Gauge(value: value.progress ?? 0) {
                        Image(systemName: "arrow.down")
                    } currentValueLabel: {
                        if let p = value.progress { Text(p, format: .percent.precision(.fractionLength(0))) }
                        else { Image(systemName: "tray") }
                    }.gaugeStyle(.accessoryCircularCapacity).tint(.indigo)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(unavailable ? NSLocalizedString("Open SwiftDL", comment: "") : stale ? NSLocalizedString("Last known progress", comment: "") : value.status)
                        .font(.headline).minimumScaleFactor(0.75)
                    Text(unavailable ? NSLocalizedString("Not synced", comment: "") : value.name ?? NSLocalizedString("Tap to add a download", comment: ""))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).privacySensitive()
                }
            }
            if let p = value.progress, compact { ProgressView(value: p).tint(.indigo) }
            Spacer(minLength: 0)
            if !unavailable {
                HStack {
                    if compact, let p = value.progress { Text(p, format: .percent.precision(.fractionLength(0))) }
                    if value.active > 0 && !stale { Text(value.speed) }
                    if !compact && allowsRefresh && value.active > 0 {
                        Spacer()
                        Text(value.updated, style: .relative)
                    } else if !compact { Spacer(); Text(String(format: NSLocalizedString("Paused %1$@ · Done %2$@", comment: ""), String(describing: value.paused), String(describing: value.completed))) }
                    else if value.active == 0 || stale { Text(value.updated, style: .time) }
                }.font(.caption2.bold()).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}
