import WidgetKit
@preconcurrency import ActivityKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct SwiftDLApp: App {
    @StateObject private var downloads = DownloadStore()
    @StateObject private var github = GHAccount()
    @StateObject private var updates = SwiftDLUpdates()
    var body: some Scene {
        WindowGroup { DownloadHomeView(store:downloads).environmentObject(github).environmentObject(updates) }
    }
}

struct DownloadItem: Identifiable, Codable {
    var id = UUID()
    var name: String
    var url: URL?
    var size: String
    var progress: Double
    var speed: String
    var speedBytes: Int64 = 0
    var transferredBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var connectionCount: Int = 0
    var fileURL: URL? = nil
    var destinationURL: URL? = nil
    var localName: String?
    var targetName: String?
    var remoteGID: String? = nil
    var state: State
    enum State: String, Codable { case downloading, paused, completed }
}

@MainActor
final class DownloadStore: ObservableObject {
    @Published var items: [DownloadItem] = [] {
        didSet { persistItems() }
    }
    @Published var showsFolderBrowser = false
    @Published var folderURL: URL?
    @Published var searchText = ""
    @Published var inputError = ""
    @Published var urlText = ""
    #if DEBUG
    @Published var selectedTab = ProcessInfo.processInfo.arguments.contains("-showGitHub") ? 4 : 0
    #else
    @Published var selectedTab = 0
    #endif
    @Published var fastestSpeed = UserDefaults.standard.integer(forKey: "fastestDownloadSpeed") {
        didSet { UserDefaults.standard.set(fastestSpeed, forKey: "fastestDownloadSpeed") }
    }
    @Published var segmentCount = (UserDefaults.standard.object(forKey: "downloadSegmentCount") as? Int ?? 8).clamped(to: 1...1024) {
        didSet { UserDefaults.standard.set(segmentCount, forKey: "downloadSegmentCount") }
    }
    @Published var githubBoostEnabled = UserDefaults.standard.object(forKey: "githubBoostEnabled") as? Bool ?? false {
        didSet { UserDefaults.standard.set(githubBoostEnabled, forKey: "githubBoostEnabled") }
    }
    private let transferSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 16
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        return URLSession(configuration: configuration)
    }()
    @Published var githubAccelerationEnabled = UserDefaults.standard.object(forKey: "githubAccelerationEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(githubAccelerationEnabled, forKey: "githubAccelerationEnabled") }
    }

    @Published var aria2Endpoint = UserDefaults.standard.string(forKey: "aria2Endpoint") ?? ""
    @Published var aria2Secret = UserDefaults.standard.string(forKey: "aria2Secret") ?? ""
    @Published var liveActivityMessage = ""
    private var downloadTasks: [UUID: Task<Void, Never>] = [:]

    init() {
        defer { publishWidget() }
        if !UserDefaults.standard.bool(forKey: "stableGitHubConcurrencyV1") {
            githubBoostEnabled = false
            UserDefaults.standard.set(false, forKey: "githubBoostEnabled")
            UserDefaults.standard.set(true, forKey: "stableGitHubConcurrencyV1")
        }
        if UserDefaults.standard.integer(forKey: "downloadSpeedMetricVersion") < 2 {
            fastestSpeed = 0
            UserDefaults.standard.set(2, forKey: "downloadSpeedMetricVersion")
        }
        if let data = UserDefaults.standard.data(forKey: "downloadItems"),
           let saved = try? JSONDecoder().decode([DownloadItem].self, from: data) {
            // Earlier versions persisted translated labels alongside the byte counts.
            let previousBundles = Bundle.main.localizations.compactMap { language in
                Bundle.main.url(forResource: language, withExtension: "lproj").flatMap(Bundle.init(url:))
            }
            func restoredLabel(_ value: String, keys: [String]) -> String {
                for key in keys {
                    for bundle in previousBundles {
                        let template = bundle.localizedString(forKey: key, value: nil, table: nil)
                        let parts = template.components(separatedBy: "%1$@")
                        if parts.count == 1 && template == value { return NSLocalizedString(key, comment: "") }
                        if parts.count == 2, value.hasPrefix(parts[0]), value.hasSuffix(parts[1]) {
                            let detail = String(value.dropFirst(parts[0].count).dropLast(parts[1].count))
                            return String(format: NSLocalizedString(key, comment: ""), detail)
                        }
                    }
                }
                return value
            }
            self.items = saved.map { savedItem in
                var item = savedItem
                item.size = item.totalBytes > 0
                    ? ByteCountFormatter.string(fromByteCount: item.totalBytes, countStyle: .file)
                    : restoredLabel(item.size, keys: ["Unknown size", "Getting file details"])
                item.speed = restoredLabel(item.speed, keys: [
                    "Canceled", "Download interrupted. Tap retry to resume.", "Download failed",
                    "Download failed: %1$@", "Could not delete: %1$@", "Save failed (%1$@). Segments retained.",
                    "Aria2 download failed", "Aria2 RPC connection failed", "Completed", "Completed via Aria2"
                ])
                item.fileURL = item.localName.map { URL.documentsDirectory.appendingPathComponent($0) }.flatMap(Self.localFile) ?? item.fileURL.flatMap(Self.localFile)
                item.destinationURL = item.targetName.map { URL.documentsDirectory.appendingPathComponent($0) }.flatMap(Self.localFile) ?? item.destinationURL.flatMap(Self.localFile) ?? item.fileURL
                if item.state == .downloading {
                    item.state = .paused
                    item.speedBytes = 0
                    item.speed = NSLocalizedString("Download interrupted. Tap retry to resume.", comment: "")
                }
                return item
            }
            persistItems()
            for item in items where item.state == .paused && item.progress == 1 && item.remoteGID == nil {
                if completeParts(item) != nil { launch(id: item.id) }
            }
        }
    }

    private static func localFile(_ url: URL) -> URL? {
        let name = url.lastPathComponent
        guard !["", ".", "..", "/"].contains(name), !name.contains("/") else { return nil }
        return URL.documentsDirectory.appendingPathComponent(name, isDirectory: false)
    }

    private func completeParts(_ item: DownloadItem) -> [URL]? {
        let dir = resumeDirectory(item.id)
        let total = item.totalBytes
        guard total > 0, let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              let saved = try? JSONDecoder().decode([Int64].self, from: data),
              saved.count == 2, saved[0] == total, (1...min(1024,total)).contains(saved[1]) else { return nil }
        let count = saved[1], chunk = total / count
        var files: [URL] = []
        let joined = dir.appendingPathComponent("joined-\(total)-\(count)")
        let size = Int64((try? joined.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let committed = size == total ? count : min(count - 1, size / chunk)
        for i in 0..<count {
            let file = dir.appendingPathComponent("\(total)-\(count)-\(i).part")
            let expected = i == count-1 ? total-i*chunk : chunk
            if i >= committed {
                guard (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(expected) else { return nil }
            }
            files.append(file)
        }
        return files
    }

    var summary: DownloadSummary {
        let active = items.filter { $0.state == .downloading }
        let paused = items.filter { $0.state == .paused }
        let focus = active.first ?? paused.first ?? items.first
        return DownloadSummary(name: focus?.name,
            progress: focus.flatMap { $0.state == .completed ? 1 : ($0.totalBytes > 0 || $0.progress > 0 ? min(1, max(0, $0.progress)) : nil) },
            speed: formatSpeed(active.reduce(Int64(0)) { $0 + $1.speedBytes }),
            active: active.count, paused: paused.count, completed: items.count - active.count - paused.count)
    }

    private var lastSnapshot: DownloadSummary?
    private var lastReload: DownloadSummary?
    @Published private(set) var widgetWritable = false
    private var widgetFile: URL?
    private var nextWidgetCheck = Date.distantPast

    func syncWidget() {
        widgetFile = nil
        nextWidgetCheck = .distantPast
        lastSnapshot = nil
        publishWidget()
    }

    private func publishWidget() {
        if widgetFile == nil, Date() >= nextWidgetCheck {
            nextWidgetCheck = Date().addingTimeInterval(15)
            widgetFile = DownloadSummary.location
        }
        let next = summary
        let changed = lastSnapshot?.active != next.active || lastSnapshot?.paused != next.paused ||
            lastSnapshot?.completed != next.completed || lastSnapshot?.name != next.name
        guard changed || (next.active > 0 &&
            next.updated.timeIntervalSince(lastSnapshot?.updated ?? .distantPast) >= 1) else { return }
        lastSnapshot = next
        var written = false
        if let widgetFile {
            do {
                try JSONEncoder().encode(next).write(to:widgetFile,options:.atomic)
                written = true
            } catch {
                self.widgetFile = nil
                nextWidgetCheck = Date().addingTimeInterval(15)
            }
        }
        let recovered = written && !widgetWritable
        if widgetWritable != written { widgetWritable = written }
        let elapsed = next.updated.timeIntervalSince(lastReload?.updated ?? .distantPast)
        let advance = abs((next.progress ?? 0) - (lastReload?.progress ?? 0))
        let firstProgress = lastReload?.progress == nil && next.progress != nil
        if recovered || changed || firstProgress || elapsed >= 15 || (advance >= 0.05 && elapsed >= 5) {
            lastReload = next
            WidgetCenter.shared.reloadTimelines(ofKind:DownloadSummary.kind)
        }
    }

    private func persistItems() {
        publishWidget()
        let records = items.map { item in
            var record = item
            record.localName = item.fileURL?.lastPathComponent
            record.targetName = item.destinationURL?.lastPathComponent
            record.fileURL = nil
            record.destinationURL = nil
            return record
        }
        guard let data = try? JSONEncoder().encode(records) else { return }
        UserDefaults.standard.set(data, forKey: "downloadItems")
    }

    func saveEngineSettings(endpoint: String, secret: String) {
        aria2Endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        aria2Secret = secret
        UserDefaults.standard.set(aria2Endpoint, forKey: "aria2Endpoint")
        UserDefaults.standard.set(aria2Secret, forKey: "aria2Secret")
    }

    var downloadPanelVisible = false

    func enqueueGitHub(_ link: URL) {
        let draft = urlText
        urlText = link.absoluteString
        add()
        urlText = draft
        if !downloadPanelVisible { selectedTab = 0 }
    }

    func add() {
        guard let url = URL(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme, ["https", "http"].contains(scheme.lowercased()), url.host != nil else {
            inputError = NSLocalizedString("Enter a full http:// or https:// download link.", comment: "")
            return
        }
        inputError = ""
        let name = url.lastPathComponent.isEmpty ? "download" : url.lastPathComponent
        let id = UUID()
        let target = uniqueDestination(for: name)
        items.insert(.init(name: name, url: url, size: NSLocalizedString("Getting file details", comment: ""), progress: 0, speed: NSLocalizedString("Preparing", comment: ""), destinationURL: target, state: .downloading), at: 0)
        items[0].id = id
        urlText = ""
        launch(id: id)
    }

    func retry(id: UUID) {
        guard let item = items.first(where: { $0.id == id }), item.state == .paused else { return }
        update(id) { $0.state = .downloading; $0.speed = NSLocalizedString("Preparing to retry", comment: "") }
        let previous = downloadTasks[id]
        previous?.cancel()
        Task {
            await previous?.value
            guard items.contains(where: { $0.id == id }) else { return }
            launch(id: id)
        }
    }

    func cancel(id: UUID) {
        downloadTasks[id]?.cancel()
        guard let item = items.first(where: { $0.id == id }) else { return }
        update(id) { $0.state = .paused; $0.speed = NSLocalizedString("Canceled", comment: ""); $0.speedBytes = 0 }
        rateSamples.removeValue(forKey: id)
        if let gid = item.remoteGID {
            let token: [Any] = aria2Secret.isEmpty ? [] : ["token:\(aria2Secret)"]
            let endpoint = aria2Endpoint
            Task { _ = try? await aria2RPC(endpoint: endpoint, method: "aria2.forceRemove", params: token + [gid]) }
        }
        Task { await endLiveActivity(id, status: NSLocalizedString("Download canceled", comment: "")) }
    }

    func deleteTask(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items[index]
        downloadTasks[id]?.cancel()
        rateSamples.removeValue(forKey: id)

        try? FileManager.default.removeItem(at: resumeDirectory(id))
        items.remove(at: index)

        if let gid = item.remoteGID {
            let token: [Any] = aria2Secret.isEmpty ? [] : ["token:\(aria2Secret)"]
            let endpoint = aria2Endpoint
            Task { _ = try? await aria2RPC(endpoint: endpoint, method: "aria2.forceRemove", params: token + [gid]) }
        }
        Task { await endLiveActivity(id, status: NSLocalizedString("Task removed", comment: "")) }
    }

    func openFolder(for fileURL: URL? = nil) {
        let directory = fileURL?.deletingLastPathComponent() ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        folderURL = directory
        var components = URLComponents(url: directory, resolvingAgainstBaseURL: false)
        components?.scheme = "shareddocuments"
        guard let url = components?.url else { showsFolderBrowser = true; return }
        UIApplication.shared.open(url, options: [:]) { opened in
            Task { @MainActor in
                if !opened { self.showsFolderBrowser = true }
            }
        }
    }

    func deleteFile(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }), let fileURL = items[index].fileURL else { return }
        do {
            if FileManager.default.fileExists(atPath: fileURL.path) { try FileManager.default.removeItem(at: fileURL) }
            items.remove(at: index)
        } catch {
            update(id) { $0.speed = String(format: NSLocalizedString("Could not delete: %1$@", comment: ""), String(describing: error.localizedDescription)) }
        }
    }

    private func launch(id: UUID) {
        guard let item = items.first(where: { $0.id == id }), let url = item.url else { return }
        downloadTasks[id]?.cancel()
        update(id) {
            $0.speedBytes = 0
            $0.remoteGID = nil
            $0.connectionCount = 0
            $0.state = .downloading
        }
        let name = item.name
        let requestedSegments = segmentCount
        let accelerateGitHub = githubAccelerationEnabled
        let boostGitHub = githubBoostEnabled
        let endpoint = aria2Endpoint
        let secret = aria2Secret
        let mirrorCandidates = accelerateGitHub ? githubMirrorURLs(for: url) : []
        rateSamples[id] = [RateSample(time: Date(), bytes: 0)]
        aria2RateSamples.removeValue(forKey: id)
        downloadTasks[id] = Task {
            if item.remoteGID == nil, let files = completeParts(item) {
                update(id) { $0.speed = NSLocalizedString("Restoring files", comment: "") }
                do { try await finishLocal(id, files: files, total: item.totalBytes) }
                catch { update(id) { $0.state = .paused; $0.speed = String(format: NSLocalizedString("Save failed (%1$@). Segments retained.", comment: ""), String(describing: (error as NSError).code)) } }
                downloadTasks[id] = nil
                return
            }
            await startLiveActivity(id: id, fileName: name)
            let mirrorURLs: [URL]
            if mirrorCandidates.isEmpty {
                mirrorURLs = []
            } else {
                update(id) { $0.speed = String(format: NSLocalizedString("Testing %1$@ mirrors", comment: ""), String(describing: mirrorCandidates.count)) }
                mirrorURLs = await rankedGitHubMirrorURLs(mirrorCandidates)
            }
            // Boost is an optional connection budget, not a throughput guarantee.
            let segments = mirrorCandidates.isEmpty ? requestedSegments : (boostGitHub ? 16 : min(requestedSegments, 8))
            guard !Task.isCancelled else { return }
            var direct = url
            if url.host?.lowercased() == "github.com",
               var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                let parts = c.percentEncodedPath.split(separator: "/")
                if parts.count >= 5 && parts[2] == "blob" {
                    c.host = "raw.githubusercontent.com"
                    c.percentEncodedPath = "/" + (Array(parts.prefix(2)) + Array(parts.dropFirst(3))).joined(separator: "/")
                    direct = c.url ?? url
                }
            }
            let sourceURLs = mirrorURLs + [direct]
            if endpoint.isEmpty {
                update(id) { $0.speed = mirrorURLs.isEmpty ? NSLocalizedString("Downloading directly", comment: "") : NSLocalizedString("Mirrors tested. Automatic failover enabled.", comment: "") }
                await download(id: id, url: sourceURLs[0], fallbackURLs: Array(sourceURLs.dropFirst()), segments: segments)
            } else {
                update(id) { $0.speed = mirrorURLs.isEmpty ? NSLocalizedString("Direct via Aria2", comment: "") : NSLocalizedString("Resuming via Aria2 mirrors", comment: "") }
                await enqueueWithAria2(id: id, urls: sourceURLs, segments: segments, endpoint: endpoint, secret: secret)
            }
            if Task.isCancelled {
                update(id) { $0.state = .paused; $0.speed = NSLocalizedString("Canceled", comment: ""); $0.speedBytes = 0 }
                await endLiveActivity(id, status: NSLocalizedString("Download canceled", comment: ""))
                downloadTasks.removeValue(forKey: id)
                return
            }
            if items.first(where: { $0.id == id })?.state == .completed { downloadTasks.removeValue(forKey: id); return }
            update(id) { $0.state = .paused; $0.speedBytes = 0 }
            await endLiveActivity(id, status: NSLocalizedString("Download failed", comment: ""))
            downloadTasks.removeValue(forKey: id)
        }
    }

    private struct RateSample { let time: Date; let bytes: Int64 }
    private var rateSamples: [UUID: [RateSample]] = [:]
    private var aria2RateSamples: [UUID: RateSample] = [:]
    private var liveActivities: [UUID: Activity<DownloadActivityAttributes>] = [:]

    @Published private(set) var mirrorTests = 0

    private func rankedGitHubMirrorURLs(_ urls: [URL]) async -> [URL] {
        mirrorTests += 1
        defer { mirrorTests -= 1 }
        let results = await withTaskGroup(of: (URL, Double?)?.self, returning: [(URL, Double?)].self) { group in
            // A silent mirror must not delay the first useful connection.
            group.addTask {
                try? await Task.sleep(for: .milliseconds(2400))
                return nil
            }
            for url in urls {
                group.addTask {
                    var request = URLRequest(url: url, timeoutInterval: 3)
                    request.setValue("bytes=0-262143", forHTTPHeaderField: "Range")
                    let start = Date()
                    do {
                        let (stream, response) = try await URLSession.shared.bytes(for: request)
                        defer { stream.task.cancel() }
                        guard let http = response as? HTTPURLResponse,
                              (200..<300).contains(http.statusCode) else { return (url, nil) }
                        if http.statusCode == 206,
                           !(http.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes 0-") ?? false) {
                            stream.task.cancel()
                            return (url, nil)
                        }
                        var received = 0
                        do {
                            for try await _ in stream {
                                received += 1
                                if received >= 262_144 {
                                    stream.task.cancel()
                                    break
                                }
                            }
                        } catch {
                            stream.task.cancel()
                        }
                        guard !Task.isCancelled, received > 0, http.mimeType != "text/html" else { return (url, nil) }
                        let elapsed = max(Date().timeIntervalSince(start), 0.001)
                        return (url, Double(received) / elapsed)
                    } catch {
                        return (url, nil)
                    }
                }
            }
            var collected: [(URL, TimeInterval?)] = []
            for await result in group {
                guard let result else { group.cancelAll(); break }
                collected.append(result)
                if collected.count == urls.count || collected.compactMap({ $0.1 }).count >= 3 {
                    group.cancelAll()
                    break
                }
            }
            return collected
        }
        let fastest = results.compactMap { result -> (URL, Double)? in
            guard let bytesPerSecond = result.1 else { return nil }
            return (result.0, bytesPerSecond)
        }.sorted { $0.1 > $1.1 }.map(\.0)
        return fastest
    }

    private func startLiveActivity(id: UUID, fileName: String) async {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            liveActivityMessage = NSLocalizedString("Enable Live Activities for SwiftDL in Settings.", comment: "")
            return
        }
        let attributes = DownloadActivityAttributes(downloadID: id.uuidString, fileName: fileName)
        let state = DownloadActivityAttributes.ContentState(progress: items.first(where: { $0.id == id })?.progress ?? 0, speed: NSLocalizedString("Preparing", comment: ""), status: NSLocalizedString("Connecting", comment: ""))
        do {
            let activity = try Activity.request(attributes: attributes, content: ActivityContent(state: state, staleDate: nil), pushType: nil)
            liveActivities[id] = activity
            if !widgetWritable { syncWidget() }
            liveActivityMessage = NSLocalizedString("Live Activity started", comment: "")
        } catch {
            liveActivityMessage = String(format: NSLocalizedString("Could not start Live Activity: %1$@", comment: ""), String(describing: error.localizedDescription))
        }
    }

    private var islandUpdates: [UUID: (time: TimeInterval, state: DownloadActivityAttributes.ContentState)] = [:]

    private func updateLiveActivity(_ id: UUID, progress: Double, speed: String, status: String) async {
        guard let activity = liveActivities[id] else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let state = DownloadActivityAttributes.ContentState(progress: min(1, max(0, progress)), speed: speed, status: status)
        if let previous = islandUpdates[id], previous.state.status == status {
            let elapsed = now - previous.time
            if elapsed < 1 || (previous.state == state && elapsed < 15) { return }
        }
        islandUpdates[id] = (now, state)
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(30))
        await activity.update(content)
    }

    private func endLiveActivity(_ id: UUID, status: String) async {
        islandUpdates[id] = nil
        guard let activity = liveActivities.removeValue(forKey: id) else { return }
        let progress = items.first(where: { $0.id == id })?.progress ?? 0
        let state = DownloadActivityAttributes.ContentState(progress: progress, speed: "", status: status)
        await activity.end(ActivityContent(state: state, staleDate: nil), dismissalPolicy: .default)
        if !widgetWritable { syncWidget() }
    }

    private func recordProgress(_ id: UUID, delta: Int64, total: Int64) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].state == .downloading else { return }
        var item = items[i]
        item.transferredBytes += delta
        item.totalBytes = total
        item.progress = total > 0 ? min(1, Double(item.transferredBytes) / Double(total)) : 0
        let now = Date()
        var samples = rateSamples[id] ?? [RateSample(time: now, bytes: 0)]
        samples.append(RateSample(time: now, bytes: item.transferredBytes))
        let cutoff = now.addingTimeInterval(-1.0)
        while samples.count > 2 && samples[1].time < cutoff { samples.removeFirst() }
        rateSamples[id] = samples
        if let first = samples.first {
            let elapsed = now.timeIntervalSince(first.time)
            if elapsed >= 0.5 {
                let recentBytes = max(0, item.transferredBytes - first.bytes)
                let currentSpeed = Int64(Double(recentBytes) / elapsed)
                item.speedBytes = currentSpeed
                item.speed = formatSpeed(currentSpeed)
                if currentSpeed > fastestSpeed { fastestSpeed = Int(currentSpeed) }
                if let activity = liveActivities[id],
                   ProcessInfo.processInfo.systemUptime - (islandUpdates[id]?.time ?? -10) >= 1 {
                    Task { [weak self] in
                        guard let self, self.liveActivities[id]?.id == activity.id,
                              let latest = self.items.first(where: { $0.id == id }), latest.state == .downloading else { return }
                        await self.updateLiveActivity(id, progress: latest.progress, speed: latest.speed,
                                                      status: NSLocalizedString("Downloading", comment: ""))
                    }
                }
            }
        }
        items[i] = item
    }

    private func uniqueDestination(for name: String) -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var suffix = 1
        var candidate = documents.appendingPathComponent(name)
        let reserved = Set(items.compactMap { $0.destinationURL?.standardizedFileURL.path })
        while FileManager.default.fileExists(atPath: candidate.path) || reserved.contains(candidate.standardizedFileURL.path) {
            let numbered = "\(stem) (\(suffix))" + (ext.isEmpty ? "" : ".\(ext)")
            candidate = documents.appendingPathComponent(numbered)
            suffix += 1
        }
        return candidate
    }

    private func githubMirrorURLs(for url: URL) -> [URL] {
        guard url.user == nil, url.password == nil,
              let host = url.host?.lowercased(),
              ["github.com", "www.github.com", "raw.githubusercontent.com", "gist.github.com", "gist.githubusercontent.com"].contains(host),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
        let safeQueryKeys: Set<String> = ["raw", "download", "plain"]
        if let queryItems = components.queryItems,
           !queryItems.allSatisfy({ safeQueryKeys.contains($0.name.lowercased()) }) { return [] }

        // GitHub's browser blob page is not the file itself; map it to raw content.
        if host == "github.com" {
            let pathParts = components.path.split(separator: "/")
            if pathParts.count >= 5, pathParts[2] == "blob" {
                components.host = "raw.githubusercontent.com"
                components.path = "/" + ([pathParts[0], pathParts[1]] + pathParts.dropFirst(3)).joined(separator: "/")
            }
        }
        guard let sourceURL = components.url else { return [] }
        let mirrorBases = [
            "https://gh-proxy.com/",
            "https://down.mxw.xx.kg/",
            "https://cdn.akaere.online/",
            "https://xsadwsd.kdns.fr/",
            "https://github.ednovas.xyz/",
            "https://tvv.tw/",
            "https://ghproxy.imciel.com/",
            "https://fastgit.cc/",
            "https://gh.idayer.com/",
            "https://gh.ddlc.top/"
        ]
        return mirrorBases.compactMap { URL(string: $0 + sourceURL.absoluteString) }
    }

    private func update(_ id: UUID, _ change: (inout DownloadItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i])
    }

    private func enqueueWithAria2(id: UUID, urls: [URL], segments: Int, endpoint: String, secret: String) async {
        do {
            let token: [Any] = secret.isEmpty ? [] : ["token:\(secret)"]
            let options: [String: String] = ["split": String(segments), "max-connection-per-server": String(segments), "min-split-size": "1M", "continue": "true", "connect-timeout": "8", "timeout": "20", "max-tries": "5", "retry-wait": "1"]
            let params: [Any] = token + [urls.map(\.absoluteString), options]
            guard let gid = try await aria2RPC(endpoint: endpoint, method: "aria2.addUri", params: params) as? String else { throw URLError(.cannotParseResponse) }
            update(id) { $0.remoteGID = gid; $0.speed = String(format: NSLocalizedString("Aria2 task created · %1$@ parts", comment: ""), String(describing: segments)) }
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(2))
                let fields = ["status", "totalLength", "completedLength", "connections", "errorMessage"]
                let query: [Any] = token + [gid, fields]
                guard let status = try await aria2RPC(endpoint: endpoint, method: "aria2.tellStatus", params: query) as? [String: Any] else { continue }
                let total = Int64(status["totalLength"] as? String ?? "") ?? 0
                let done = Int64(status["completedLength"] as? String ?? "") ?? 0
                let connections = Int(status["connections"] as? String ?? "") ?? 0
                let state = status["status"] as? String ?? "active"
                let now = Date()
                let speed: Int64
                if state == "active", let previous = aria2RateSamples[id], done >= previous.bytes {
                    let elapsed = now.timeIntervalSince(previous.time)
                    speed = elapsed >= 0.5 ? Int64(Double(done - previous.bytes) / elapsed) : 0
                } else {
                    speed = 0
                }
                if state == "active" {
                    aria2RateSamples[id] = RateSample(time: now, bytes: done)
                } else {
                    aria2RateSamples.removeValue(forKey: id)
                }
                update(id) {
                    if total > 0 { $0.size = ByteCountFormatter.string(fromByteCount: total, countStyle: .file); $0.progress = Double(done) / Double(total) }
                    $0.speedBytes = state == "active" ? speed : 0
                    $0.connectionCount = state == "active" ? connections : 0
                    if speed > fastestSpeed { fastestSpeed = Int(min(speed, Int64(Int.max))) }
                    $0.speed = state == "active" ? formatSpeed(speed) : state
                    if state == "complete" {
                        $0.progress = 1; $0.speedBytes = 0; $0.speed = NSLocalizedString("Completed via Aria2", comment: ""); $0.state = .completed
                        $0.fileURL = nil
                    }
                    if state == "error" { $0.speed = status["errorMessage"] as? String ?? NSLocalizedString("Aria2 download failed", comment: ""); $0.state = .paused }
                }
                await updateLiveActivity(id, progress: total > 0 ? Double(done) / Double(total) : 0, speed: formatSpeed(speed), status: state == "active" ? NSLocalizedString("Downloading", comment: "") : state)
                if ["complete", "error", "removed"].contains(state) {
                    aria2RateSamples.removeValue(forKey: id)
                    if state == "complete" { await endLiveActivity(id, status: NSLocalizedString("Download complete", comment: "")) }
                    else { await endLiveActivity(id, status: NSLocalizedString("Download stopped", comment: "")) }
                    break
                }
            }
        } catch {
            update(id) { $0.speed = NSLocalizedString("Aria2 RPC connection failed", comment: ""); $0.state = .paused }
            await endLiveActivity(id, status: NSLocalizedString("Aria2 connection failed", comment: ""))
        }
    }

    private func aria2RPC(endpoint: String, method: String, params: [Any]) async throws -> Any? {
        guard let url = URL(string: endpoint) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": UUID().uuidString, "method": method, "params": params])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw URLError(.badServerResponse) }
        if object["error"] != nil { throw URLError(.cannotParseResponse) }
        return object["result"]
    }

    private func resumeDirectory(_ id: UUID) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DownloadParts", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func finishLocal(_ id: UUID, files: [URL], total: Int64) async throws {
            try Task.checkCancellation()
            guard let item = items.first(where: { $0.id == id }),
                  var destination = item.destinationURL.flatMap(Self.localFile) else { throw CocoaError(.fileNoSuchFile) }
            try FileManager.default.createDirectory(at: URL.documentsDirectory, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destination.path) {
                destination = uniqueDestination(for: destination.lastPathComponent)
            }
            try await BlockTransfer.merge(files, into: destination, total: total)
            update(id) { $0.transferredBytes = total > 0 ? total : Int64((try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0); $0.name = destination.lastPathComponent; $0.progress = 1; $0.speedBytes = 0; $0.speed = NSLocalizedString("Completed", comment: ""); $0.state = .completed; $0.fileURL = destination; $0.destinationURL = destination }
            await endLiveActivity(id, status: NSLocalizedString("Download complete", comment: ""))
            rateSamples.removeValue(forKey: id)
            try? FileManager.default.removeItem(at: resumeDirectory(id))
    }

    private func download(id: UUID, url: URL, fallbackURLs: [URL], segments: Int) async {
        do {
            let candidates = [url] + fallbackURLs
            var length: Int64 = 0
            var primary: URL?
            var single: (URL, Int64)?
            for candidate in candidates {
                try Task.checkCancellation()
                var probe = URLRequest(url: candidate, timeoutInterval: 5)
                probe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
                probe.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                guard let (stream, response) = try? await transferSession.bytes(for: probe) else { continue }
                stream.task.cancel()
                guard let http = response as? HTTPURLResponse,
                      fallbackURLs.isEmpty || http.mimeType != "text/html" else { continue }
                if http.statusCode == 206, let range = http.value(forHTTPHeaderField: "Content-Range"),
                   range.hasPrefix("bytes 0-0/"), let n = Int64(range.dropFirst(10)), n > 0 {
                    primary = candidate
                    length = n
                    break
                }
                if http.statusCode == 200, single == nil { single = (candidate, max(0, http.expectedContentLength)) }
            }
            guard let first = primary ?? single?.0 else { throw URLError(.badServerResponse) }
            let supportsRanges = primary != nil
            if !supportsRanges { length = single?.1 ?? 0 }
            let sources = [first] + candidates.filter { $0 != first }
            let effectiveConnections = supportsRanges ? min(segments, max(1, Int(length / 1_048_576))) : 1
            update(id) {
                $0.size = length > 0 ? ByteCountFormatter.string(fromByteCount: length, countStyle: .file) : NSLocalizedString("Unknown size", comment: "")
                $0.totalBytes = length
                $0.connectionCount = effectiveConnections
                if !supportsRanges { $0.speed = NSLocalizedString("Server does not support ranges. Using one connection.", comment: "") }
            }
            let directory = resumeDirectory(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let total = length
            let manifest = directory.appendingPathComponent("manifest.json")
            let saved = (try? Data(contentsOf: manifest)).flatMap { try? JSONDecoder().decode([Int64].self, from: $0) }
            // Keep a queue of smaller ranges so the next free worker takes more work.
            let workers = min(16, effectiveConnections)
            let budget = min(1024, max(effectiveConnections, workers * 8))
            var count = workers > 1 ? max(effectiveConnections, min(budget, Int(total / 4_194_304))) : 1
            if supportsRanges, let saved, saved.count == 2, saved[0] == total,
               (1...min(1024, total)).contains(saved[1]) { count = Int(saved[1]) }
            let n = count
            if supportsRanges {
                try JSONEncoder().encode([total, Int64(n)]).write(to: manifest, options: .atomic)
            }
            let chunk = total / Int64(n)
            let files = (0..<n).map { directory.appendingPathComponent(supportsRanges ? "\(total)-\(n)-\($0).part" : "single.tmp") }
            let offsets = try files.enumerated().map { i, file -> Int64 in
                if !FileManager.default.fileExists(atPath: file.path) {
                    guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                }
                let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                let limit = i == n-1 ? total - Int64(i)*chunk : chunk
                if !supportsRanges || Int64(size) > limit { try Data().write(to: file); return 0 }
                return Int64(size)
            }
            let restored = offsets.reduce(0,+)
            let remaining = offsets.indices.map { i in
                (i == n - 1 ? total - Int64(i) * chunk : chunk) - offsets[i]
            }
            let pending = offsets.indices.filter { !supportsRanges || remaining[$0] > 0 }
                .sorted { remaining[$0] > remaining[$1] }
            let limit = min(pending.count, workers)
            update(id) {
                $0.transferredBytes = restored
                $0.progress = total > 0 ? Double(restored)/Double(total) : 0
                $0.connectionCount = limit
            }
            rateSamples[id] = [RateSample(time: Date(), bytes: restored)]
            let tracker = ActiveParts(restored)
            let meter = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    guard let current = items.first(where: { $0.id == id }), current.state == .downloading else { return }
                    guard let done = tracker.sample(files, offsets) else { continue }
                    if done < current.transferredBytes { rateSamples[id] = [RateSample(time: Date(), bytes: done)] }
                    recordProgress(id, delta: done - current.transferredBytes, total: total)
                }
            }
            defer { meter.cancel() }
            try await withThrowingTaskGroup(of: Int.self) { group in
                for (position, i) in pending.enumerated() {
                    if position >= limit, let finished = try await group.next() {
                        tracker.finish(finished, remaining[finished])
                    }
                    tracker.running.insert(i)
                    try Task.checkCancellation()
                    group.addTask {
                        let start = Int64(i)*chunk
                        let end = i == n-1 ? total-1 : start+chunk-1
                        let file = files[i]
                        let handle = try FileHandle(forWritingTo: file)
                        defer { try? handle.close() }
                        var failure: any Error = URLError(.networkConnectionLost)
                        for (index, source) in sources.enumerated() {
                            try Task.checkCancellation()
                            if !supportsRanges { try handle.truncate(atOffset: 0) }
                            let offset = start + Int64(try handle.seekToEnd())
                            if supportsRanges && offset > end { return i }
                            do {
                                try await BlockTransfer.fetch(source, handle: handle, offset: offset, end: end,
                                    total: total, ranged: supportsRanges, mirror: !fallbackURLs.isEmpty,
                                    canSwitch: index+1 < sources.count)
                                return i
                            } catch {
                                try Task.checkCancellation()
                                if error is CocoaError { throw error }
                                failure = error
                            }
                        }
                        throw failure
                    }
                }
                var active = limit
                while let finished = try await group.next() {
                    tracker.finish(finished, remaining[finished])
                    active -= 1
                    update(id) { $0.connectionCount = active }
                }
            }
            meter.cancel()
            try Task.checkCancellation()
            update(id) {
                $0.speedBytes = 0
                $0.speed = NSLocalizedString("Merging files", comment: "")
                $0.connectionCount = 0
                if total > 0 { $0.transferredBytes = total; $0.progress = 1 }
            }
            await updateLiveActivity(id, progress: 1, speed: "", status: NSLocalizedString("Merging files", comment: ""))
            try await finishLocal(id, files: files, total: total)
        } catch {
            update(id) { $0.speed = String(format: NSLocalizedString("Download failed: %1$@", comment: ""), String(describing: error.localizedDescription)); $0.speedBytes = 0; $0.state = .paused }
            await endLiveActivity(id, status: NSLocalizedString("Download failed", comment: ""))
        }
    }
}

private struct BookPosture: ViewModifier {
    @Binding var book: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content.onHingeChange { _, context in
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-previewBook") { return }
                #endif
                let open = context.hinge?.status == .partiallyOpen
                if book != open { book = open }
            }
        } else { content }
    }
}

enum SwiftDLProject {
    static let repository = "lkg-0111/SwiftDL"
    static let url = URL(string:"https://github.com/" + repository)!
    static let author = URL(string:"https://github.com/lkg-0111")!
    static var title: String { NSLocalizedString("Star SwiftDL on GitHub?",comment:"") }
    static var skip: String { NSLocalizedString("Not now",comment:"") }
}

@MainActor
final class SwiftDLUpdates: ObservableObject {
    @Published private(set) var checking = false
    @Published private(set) var message: String?
    @Published private(set) var tag: String?
    @Published private(set) var banner = false
    private var attempted = Date.distantPast
    private let defaults = UserDefaults.standard
    let version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "1.0"

    var releaseURL: URL {
        SwiftDLProject.url.appendingPathComponent("releases/tag/" + (tag ?? ""))
    }

    func hide() {
        if let tag { defaults.set(tag,forKey:"updates.dismissed") }
        banner = false
    }

    private func apply(_ latest: String?, automatic: Bool) {
        if let latest, SwiftDLRelease.newer(latest,than:version) {
            tag = latest
            banner = automatic && defaults.string(forKey:"updates.dismissed") != latest
            message = nil
        } else {
            tag = nil
            banner = false
            message = latest == nil ? NSLocalizedString("No stable releases yet",comment:"") : NSLocalizedString("Up to date",comment:"")
        }
    }

    func check(automatic: Bool) async {
        guard !checking else { return }
        let now = Date()
        if automatic {
            guard now.timeIntervalSince(attempted) > 900 else { return }
            if let last = defaults.object(forKey:"updates.date") as? Date,
               (0..<86400).contains(now.timeIntervalSince(last)) {
                apply(defaults.string(forKey:"updates.latest"),automatic:true)
                return
            }
        }
        attempted = now
        checking = true
        defer { checking = false }
        do {
            let releases: [SwiftDLRelease] = try await GHAPI().get("repos/" + SwiftDLProject.repository + "/releases",["per_page":"100"])
            let latest = SwiftDLRelease.latest(releases)
            defaults.set(latest,forKey:"updates.latest")
            defaults.set(now,forKey:"updates.date")
            apply(latest,automatic:automatic)
        } catch {
            if Task.isCancelled { attempted = .distantPast; return }
            message = NSLocalizedString("Update check failed. Try again.",comment:"")
        }
    }
}

struct DownloadHomeView: View {
    @EnvironmentObject private var updates: SwiftDLUpdates
    @AppStorage("SwiftDL.didInviteOnLaunch") private var invited = false
    @State private var invite = false
    @Environment(\.openURL) private var openURL
    #if DEBUG
    @State private var book = ProcessInfo.processInfo.arguments.contains("-previewBook")
    #else
    @State private var book = false
    #endif
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var phase
    @ObservedObject var store: DownloadStore

    var body: some View {
        GeometryReader { proxy in
            DownloadWorkspace(store: store, width: proxy.size.width, book: book,
                              largeText: typeSize.isAccessibilitySize)
        }
        .modifier(BookPosture(book: $book))
        .task(id:phase) {
            if phase == .active { await updates.check(automatic:true) }
        }
        .safeAreaInset(edge:.top,spacing:0) {
            if updates.banner, !invite, let tag = updates.tag {
                HStack {
                    Button {
                        openURL(updates.releaseURL)
                        updates.hide()
                    } label: {
                        Label(NSLocalizedString("Update available",comment:"") + " · " + tag,systemImage:"arrow.up.circle.fill")
                    }
                    Spacer()
                    Button { updates.hide() } label: {
                        Image(systemName:"xmark.circle.fill").frame(width:44,height:44)
                    }.accessibilityLabel(SwiftDLProject.skip)
                }.padding(.horizontal).background(.regularMaterial)
            }
        }
        .onAppear {
            if !invited { invited = true; invite = true }
        }
        .alert(SwiftDLProject.title, isPresented:$invite) {
            Button(NSLocalizedString("Open GitHub link",comment:"")) {
                openURL(SwiftDLProject.url)
            }
            Button(SwiftDLProject.skip,role:.cancel) {}
        } message: { Text(SwiftDLProject.repository) }
        .onChange(of:phase) { _, next in
            if next == .active || next == .background { store.syncWidget() }
        }
    }
}

private struct PersistentTabBar: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.tabBarMinimizeBehavior(.never)
        } else {
            content
        }
    }
}

private struct DownloadWorkspace: View {
    @EnvironmentObject private var updates: SwiftDLUpdates
    @ObservedObject var store: DownloadStore
    let width: CGFloat
    let book: Bool
    let largeText: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var split: Bool { width >= (largeText ? 980 : 640) }
    private var panelWidth: CGFloat {
        guard split else { return 0 }
        return book || width < 760 ? width / 2 : min(480, max(360, width * 0.41))
    }
    private var rightWidth: CGFloat { width - panelWidth - (split ? 1 : 0) }
    private var compactPanel: Bool { (split ? panelWidth : width) < 420 || largeText }
    private var compactPage: Bool { rightWidth < 500 || largeText }
    private var activeItems: [DownloadItem] { store.items.filter { $0.state != .completed } }
    private let ink = Color.primary
    private let violet = Color(red: 0.40, green: 0.31, blue: 0.94)
    private let canvas = Color(uiColor: .systemGroupedBackground)

    var body: some View {
        HStack(spacing: 0) {
            if split {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(NSLocalizedString("Downloads", comment: "")).font(.title.bold())
                        addCard
                        overview
                        if store.selectedTab != 0 && !activeItems.isEmpty {
                            taskList("", activeItems, true, inPanel: true)
                        }
                    }.padding(.horizontal, 16).padding(.vertical, 20)
                }
                .frame(width: panelWidth)
                .background(canvas.ignoresSafeArea())
                Divider().frame(width: 1)
            }
            pages
                .modifier(PersistentTabBar())
                .environment(\.horizontalSizeClass, .compact)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: split, initial: true) { _, visible in
            store.downloadPanelVisible = visible
        }
        .tint(violet)
        .onOpenURL { incoming in
            guard incoming.scheme == "swiftdl", incoming.host == "download",
                  let raw = URLComponents(url: incoming, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "url" })?.value,
                  let link = URL(string: raw),
                  ["http", "https"].contains(link.scheme?.lowercased() ?? ""),
                  link.host != nil, link.user == nil, link.password == nil else { return }
            store.showsFolderBrowser = false
            if !split { store.selectedTab = 0 }
            store.urlText = raw
            store.inputError = ""
        }
        .sheet(isPresented: $store.showsFolderBrowser) {
            DownloadFolderBrowser(directory: store.folderURL)
        }

    }

    private var pages: some View {
        TabView(selection: $store.selectedTab) {
            screen(title: NSLocalizedString("Downloads", comment: ""), items: activeItems, showsComposer: true)
                .tabItem { Label(NSLocalizedString("Download", comment: ""), systemImage: "arrow.down.circle") }.tag(0)
            GitHubHome(store: store)
                .tabItem { Label("GitHub", systemImage: "chevron.left.forwardslash.chevron.right") }.tag(4)
            screen(title: NSLocalizedString("Completed", comment: ""), items: store.items.filter { $0.state == .completed })
                .tabItem { Label(NSLocalizedString("Done", comment: ""), systemImage: "checkmark.circle") }.tag(1)
            screen(title: NSLocalizedString("Files", comment: ""), items: store.items.filter { $0.state == .completed && $0.fileURL != nil })
                .tabItem { Label(NSLocalizedString("Files", comment: ""), systemImage: "folder") }.tag(2)
            ScrollView(showsIndicators: false) { settingsView.padding(.horizontal, compactPage ? 16 : 22).frame(maxWidth: 760).frame(maxWidth: .infinity) }
                .tabItem { Label(NSLocalizedString("Settings", comment: ""), systemImage: "gearshape") }.tag(3)
        }
    }

    private func screen(title: String, items: [DownloadItem], showsComposer: Bool = false) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: compactPage ? 14 : 22) {
                if !showsComposer || !split {
                    Text(title).font(.largeTitle.bold()).foregroundStyle(ink)
                }
                if showsComposer && !split { addCard; overview }
                taskList(title, items, showsComposer)
            }
            .padding(.horizontal, compactPage ? 16 : 22).padding(.top, 16).padding(.bottom, 24)
        }.background(canvas.ignoresSafeArea()).toolbar(.visible, for: .tabBar)
    }

    @ViewBuilder private func taskList(_ title: String, _ items: [DownloadItem], _ showsComposer: Bool, inPanel: Bool = false) -> some View {
        let available = inPanel ? panelWidth - 32 : rightWidth - (compactPage ? 32 : 44)
        let count = largeText ? 1 : max(1, Int((available + 14) / 390))
        let compact = (available - CGFloat(count - 1) * 14) / CGFloat(count) < 440
        if !showsComposer {
            Button { store.openFolder() } label: {
                Label(NSLocalizedString("Open downloads folder", comment: ""), systemImage: "folder")
            }.buttonStyle(.bordered)
        }
        if showsComposer {
            Text(showsComposer ? NSLocalizedString("Queue", comment: "") : title)
            .font(.system(size: 21, weight: .bold, design: .rounded)).foregroundStyle(ink)
        }
        if !inPanel && (!compact || !items.isEmpty || !store.searchText.isEmpty) {
            TextField(NSLocalizedString("Search by name or link", comment: ""), text: $store.searchText)
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel(NSLocalizedString("Search downloads", comment: ""))
        }
        if items.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "arrow.down.doc").font(.system(size: 28)).foregroundStyle(violet.opacity(0.55))
                Text(showsComposer ? NSLocalizedString("No downloads yet", comment: "") : NSLocalizedString("No files", comment: "")).font(.system(size: 14, weight: .semibold)).foregroundStyle(ink)
                if showsComposer && !compact { Text(NSLocalizedString("Paste a link to get started", comment: "")).font(.system(size: 12)).foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity).padding(.vertical, compact ? 20 : 34).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
        } else {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 14), count: count), spacing: 12) {
                ForEach(items.filter { inPanel || store.searchText.isEmpty || $0.name.localizedCaseInsensitiveContains(store.searchText) || ($0.url?.absoluteString.localizedCaseInsensitiveContains(store.searchText) ?? false) }) { item in
                    DownloadRow(item: item, compact: compact, violet: violet, ink: ink,
                                onCancel: { store.cancel(id: item.id) },
                                onRetry: { store.retry(id: item.id) },
                                onDeleteTask: { store.deleteTask(id: item.id) },
                                onDelete: { store.deleteFile(id: item.id) },
                                onOpenFolder: { store.openFolder(for: item.fileURL) })
                }
            }
        }
    }

    private var totalSpeedLabel: String {
        let speed = store.items.filter { $0.state == .downloading }.reduce(Int64(0)) { $0 + $1.speedBytes }
        return formatSpeed(speed)
    }

    private var availableStorageLabel: String {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let values = try? documents.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var pasteLink: some View {
    PasteButton(payloadType: String.self) { values in
                    if let value = values.first { store.urlText = value.trimmingCharacters(in: .whitespacesAndNewlines) }
                }
    }

    private var addCard: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 10) {
                Image(systemName: "link").foregroundStyle(violet)
                TextField(NSLocalizedString("Paste download link", comment: ""), text: $store.urlText).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().font(.system(size: 15))
                if compactPanel { pasteLink.labelStyle(.iconOnly).fixedSize() }
            }
            if !compactPanel || !store.aria2Endpoint.isEmpty {
              HStack {
                if !compactPanel { pasteLink }
                Spacer()
                Text(store.aria2Endpoint.isEmpty ? NSLocalizedString("Save on this device", comment: "") : NSLocalizedString("Save on the Aria2 device", comment: "")).font(.caption).foregroundStyle(.secondary)
            }
            }
            if !store.inputError.isEmpty { Text(store.inputError).font(.subheadline).foregroundStyle(.red) }
            Divider()
            HStack {
                Menu {
                    ForEach([1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024], id: \.self) { count in
                        Button { store.segmentCount = count } label: {
                            if store.segmentCount == count { Label(String(format: NSLocalizedString("%1$@ parts", comment: ""), String(describing: count)), systemImage: "checkmark") }
                            else { Text(String(format: NSLocalizedString("%1$@ parts", comment: ""), String(describing: count))) }
                        }
                    }
                } label: {
                    Label(String(format: NSLocalizedString("%1$@ parts", comment: ""), String(describing: store.segmentCount)), systemImage: "square.split.2x2")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(violet)
                        .padding(.horizontal, 11).padding(.vertical, 8)
                        .modifier(AdaptiveGlassCapsule())
                }
                
                Spacer()
                Button(action: store.add) {
                    HStack(spacing: 7) { Text(NSLocalizedString("Start", comment: "")); Image(systemName: "arrow.down") }
                        .font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 17).padding(.vertical, 11).background(violet, in: Capsule())
                }
            }
            if store.mirrorTests > 0 {
                HStack {
                    Image(systemName: "bolt.fill").foregroundStyle(violet)
                    Text(NSLocalizedString("GitHub acceleration", comment: "")).font(.subheadline)
                    Spacer()
                    if !reduceMotion { ProgressView().controlSize(.small) }
                }
                if !reduceMotion { ProgressView().progressViewStyle(.linear).tint(violet) }
            }
            Toggle(isOn: $store.githubAccelerationEnabled) {
                Label(NSLocalizedString("GitHub acceleration", comment: ""), systemImage: "hare.fill")
                    .font(.subheadline).foregroundStyle(ink)
            }
            .tint(violet)
            Toggle(compactPanel ? NSLocalizedString("High speed (up to 16)", comment: "") : NSLocalizedString("GitHub high speed · Up to 16 connections", comment: ""), isOn: $store.githubBoostEnabled)
                .font(.subheadline).tint(violet)
            if !compactPanel { Text(NSLocalizedString("New downloads use up to 16 connections, fewer for small files. Resuming preserves existing segments. Turn this off if the network is congested.", comment: ""))
                .font(.system(size: 10)).foregroundStyle(.secondary) }
        }
        .padding(16).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22)).shadow(color: ink.opacity(0.06), radius: 18, y: 8)
    }

    private var settingsView: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(NSLocalizedString("Download settings", comment: "")).font(.system(size: 30, weight: .bold, design: .rounded)).foregroundStyle(ink)
            if compactPage {
                LabeledContent(NSLocalizedString("Peak speed", comment: ""), value: formatSpeed(Int64(store.fastestSpeed)))
            }
            GitHubSystemDNS().padding(16).background(Color(uiColor:.secondarySystemGroupedBackground),in:RoundedRectangle(cornerRadius:20))
            DisclosureGroup(NSLocalizedString("Safari extension", comment: "")) {
                Text(NSLocalizedString("Enable SwiftDL in Safari and grant site access. Choose SwiftDL when tapping a file, then verify the link. Allow GitHub, api.github.com, githubfast.com and cdn.jsdelivr.net. Slow public pages can use a third-party read-only mirror that receives the page path. Choose Automatic, Ask or Off in Safari. Quick README viewing is also available.", comment: ""))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            SummaryCard(value: store.summary, compact: compactPage)
                .padding(18).frame(height: 160)
                .background(Color.indigo.opacity(0.09), in: RoundedRectangle(cornerRadius: 22))
            HStack {
                if store.widgetWritable {
                    TimelineView(.periodic(from:.now,by:10)) { _ in
                        if let file = DownloadSummary.location,
                           let read = try? DownloadSummary.receipt(file).resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate {
                            Label { Text(read,style:.relative) } icon: { Image(systemName:"checkmark.circle") }
                        } else {
                            Text(NSLocalizedString("Waiting for widget",comment:""))
                        }
                    }
                } else {
                    Text(NSLocalizedString("App Group unavailable. Sign both targets with the same group.",comment:""))
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button { store.syncWidget() } label: {
                    Label(NSLocalizedString("Sync widget",comment:""),systemImage:"arrow.clockwise")
                }.buttonStyle(.bordered)
            }.font(.footnote)
            VStack(alignment: .leading, spacing: 12) {
                Text("Aria2 Next JSON-RPC").font(.system(size: 16, weight: .bold)).foregroundStyle(ink)
                if !compactPage { Text(NSLocalizedString("Connect to a running Aria2 Next instance. Files are saved on the remote device. Leave blank for local downloads.", comment: ""))
                    .font(.system(size: 12)).foregroundStyle(.secondary) }
                TextField(NSLocalizedString("http://host:6800/jsonrpc", comment: ""), text: Binding(get: { store.aria2Endpoint }, set: { store.saveEngineSettings(endpoint: $0, secret: store.aria2Secret) }))
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().padding(12).background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                SecureField(NSLocalizedString("RPC secret (optional)", comment: ""), text: Binding(get: { store.aria2Secret }, set: { store.saveEngineSettings(endpoint: store.aria2Endpoint, secret: $0) }))
                    .padding(12).background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                if !compactPage { Label(NSLocalizedString("Up to 1,024 parts. See the task for actual connections.", comment: ""), systemImage: "arrow.trianglehead.branch").font(.system(size: 12, weight: .semibold)).foregroundStyle(violet) }
            }.padding(18).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
            VStack(alignment: .leading, spacing: 8) {
                DisclosureGroup(NSLocalizedString("About GitHub acceleration", comment: "")) {
                Text(NSLocalizedString("SwiftDL tests up to 256 KB per mirror and ranks mirrors by speed. High-speed mode uses up to 16 connections, fewer for small files. If mirrors fail, SwiftDL retries directly. Mirrors may log URLs. Never use them for links containing tokens or private data.", comment: ""))
                    .font(.subheadline).foregroundStyle(.secondary)
                }
            }.padding(18).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
            VStack(alignment: .leading, spacing: 8) {
                Text(NSLocalizedString("Dynamic Island and Live Activities", comment: "")).font(.system(size: 16, weight: .bold)).foregroundStyle(ink)
                if !compactPage || !store.liveActivityMessage.isEmpty {
                    Text(store.liveActivityMessage.isEmpty ? NSLocalizedString("Enable Live Activities for SwiftDL in Settings. Dynamic Island requires a compatible iPhone.", comment: "") : store.liveActivityMessage)
                    .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Text(NSLocalizedString("Shown during downloads", comment: "")).foregroundStyle(.secondary)
                }
            }.padding(18).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
            VStack(alignment:.leading, spacing:14) {
                HStack {
                    Label(NSLocalizedString("About",comment:""),systemImage:"info.circle").font(.headline)
                    Spacer()
                    Text("SwiftDL " + (Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? ""))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Button {
                    Task { await updates.check(automatic:false) }
                } label: {
                    HStack {
                        Label(NSLocalizedString("Check for updates",comment:""),systemImage:"arrow.triangle.2.circlepath")
                        Spacer()
                        if updates.checking { ProgressView() }
                    }
                }.disabled(updates.checking)
                if let tag = updates.tag {
                    Link(destination:updates.releaseURL) {
                        Label(NSLocalizedString("Update available",comment:"") + " · " + tag,systemImage:"arrow.up.right.square")
                    }.buttonStyle(.bordered)
                }
                if let message = updates.message, !updates.checking {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
                Divider()
                Link(destination:SwiftDLProject.author) {
                    LabeledContent(NSLocalizedString("Author",comment:"")) { Text("@lkg-0111") }
                }
                Divider()
                Link(destination:SwiftDLProject.url) {
                    HStack {
                        Label(SwiftDLProject.repository,systemImage:"chevron.left.forwardslash.chevron.right")
                        Spacer()
                        Image(systemName:"arrow.up.right")
                    }
                }
            }.padding(18).background(Color(uiColor:.secondarySystemGroupedBackground),in:RoundedRectangle(cornerRadius:20))
            Spacer(minLength: compactPage ? 24 : 220)
        }.padding(.top, 18)
    }

    private var phoneMetrics: some View {
        Group {
            VStack(alignment: .leading) {
                Text(NSLocalizedString("Speed", comment: "")).font(.subheadline)
                Text(totalSpeedLabel).font(.title3.bold()).monospacedDigit()
            }
            Spacer(minLength: 8)
            VStack(alignment: .leading) {
                Text(NSLocalizedString("Available", comment: "")).font(.subheadline)
                Text(availableStorageLabel).font(.title3.bold())
            }
        }
    }

    @ViewBuilder private var overview: some View {
        if compactPanel || book {
            ViewThatFits(in: .horizontal) {
                HStack { phoneMetrics }
                VStack(alignment: .leading) { phoneMetrics }
            }
            .foregroundStyle(.white)
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(violet.gradient, in: RoundedRectangle(cornerRadius: 20))
        } else {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack { Text(NSLocalizedString("Download speed · MB/s", comment: "")).font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.78)); Spacer(); Image(systemName: "waveform.path").foregroundStyle(.white.opacity(0.8)) }
                Text(totalSpeedLabel).font(.system(size: 26, weight: .bold, design: .rounded)).foregroundStyle(.white)
                HStack(spacing: 5) { Circle().fill(Color(red: 0.42, green: 0.91, blue: 0.66)).frame(width: 6, height: 6); Text(String(format: NSLocalizedString("Peak %1$@", comment: ""), String(describing: formatSpeed(Int64(store.fastestSpeed))))).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.8)) }
            }
            .padding(18).frame(maxWidth: .infinity, alignment: .leading).background(LinearGradient(colors: [violet, Color(red: 0.57, green: 0.39, blue: 0.98)], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 23))
            VStack(spacing: 8) {
                Image(systemName: "externaldrive.fill").font(.system(size: 19)).foregroundStyle(violet)
                Text(NSLocalizedString("Available", comment: "")).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                Text(availableStorageLabel).font(.system(size: 14, weight: .bold, design: .rounded)).foregroundStyle(ink).lineLimit(1).minimumScaleFactor(0.75)
            }.frame(width: 100, height: 117).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
        }
    }
    }
}

struct DownloadRow: View {
    let item: DownloadItem
    let compact: Bool
    let violet: Color
    let ink: Color
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onDeleteTask: () -> Void
    let onDelete: () -> Void
    let onOpenFolder: () -> Void
    var body: some View {
        HStack(spacing: compact ? 8 : 13) {
            if !compact { ZStack {
                RoundedRectangle(cornerRadius: 14).fill(item.state == .completed ? Color.green.opacity(0.1) : violet.opacity(0.1)).frame(width: 48, height: 48)
                Image(systemName: item.state == .completed ? "doc.text.fill" : "arrow.down.doc.fill").font(.system(size: 18)).foregroundStyle(item.state == .completed ? .green : violet)
            } }
            VStack(alignment: .leading, spacing: 7) {
                HStack { Text(item.name).font(.subheadline.weight(.semibold)).foregroundStyle(ink).lineLimit(2); Spacer(minLength: 3); if !compact { Text(item.size).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary) } }
                if compact { Text(item.size).font(.subheadline).foregroundStyle(.secondary) }
                if item.state != .completed {
                    ProgressView(value: item.progress).tint(violet)
                    HStack {
                        Text(item.speed).foregroundStyle(violet).lineLimit(compact ? nil : 2).monospacedDigit()
                        if !compact && item.connectionCount > 0 { Text(String(format: NSLocalizedString("· %1$@ connections", comment: ""), String(describing: item.connectionCount))).foregroundStyle(.secondary).lineLimit(1) }
                        Spacer(minLength: 2)
                        Text("\(Int(item.progress * 100))%").foregroundStyle(.secondary)
                    }.font(compact ? .subheadline.weight(.semibold) : .system(size: 10, weight: .semibold))
                } else if !compact || item.fileURL == nil { Text(item.fileURL == nil ? NSLocalizedString("Saved on the Aria2 device", comment: "") : NSLocalizedString("Tap the folder to open or share.", comment: "")).font(compact ? .subheadline : .system(size: 11, weight: .medium)).foregroundStyle(.secondary) }
            }
            if item.state == .downloading {
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 19)).foregroundStyle(.secondary)
                }.accessibilityLabel(NSLocalizedString("Cancel download", comment: ""))
            } else if item.state == .paused {
                Button(action: onRetry) {
                    Image(systemName: "arrow.clockwise.circle.fill").font(.system(size: 19)).foregroundStyle(violet)
                }.accessibilityLabel(NSLocalizedString("Retry download", comment: ""))
            } else if item.fileURL != nil {
                Button(action: onOpenFolder) {
                    Image(systemName: "folder").font(.system(size: 15, weight: .semibold)).foregroundStyle(violet).padding(6)
                }.accessibilityLabel(NSLocalizedString("Open or share in Files", comment: ""))
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash").font(.system(size: 14, weight: .semibold)).foregroundStyle(.red).padding(6)
                }.accessibilityLabel(NSLocalizedString("Delete downloaded file", comment: ""))
            }
        }
        .padding(14).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 19))
        .contextMenu {
            if let fileURL = item.fileURL {
                Button(action: onOpenFolder) { Label(NSLocalizedString("Show in folder", comment: ""), systemImage: "folder") }
                ShareLink(item: fileURL) { Label(NSLocalizedString("Share file", comment: ""), systemImage: "square.and.arrow.up") }
            }
            if let url = item.url {
                ShareLink(item: url) { Label(NSLocalizedString("Share original link", comment: ""), systemImage: "square.and.arrow.up") }
            }
            if item.state == .paused {
                Button(action: onRetry) { Label(NSLocalizedString("Retry download", comment: ""), systemImage: "arrow.clockwise") }
            }
            if item.state != .completed {
                Button(role: .destructive, action: onDeleteTask) {
                    Label(NSLocalizedString("Remove download", comment: ""), systemImage: "trash")
                }
            }
        }
    }
}

private func formatSpeed(_ bytesPerSecond: Int64) -> String {
    String(format: "%.2f MB/s", locale: Locale.current, Double(bytesPerSecond) / 1_000_000)
}

private extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int { Swift.min(Swift.max(self, range.lowerBound), range.upperBound) }
}

struct AdaptiveGlassCapsule: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content.background(.ultraThinMaterial, in: Capsule())
        }
    }
}

private struct DownloadFolderBrowser: UIViewControllerRepresentable {
    let directory: URL?
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
        picker.directoryURL = directory
        picker.allowsMultipleSelection = false
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}

// Each session serializes its callbacks. Only those callbacks write to its file handle.
private final class BlockTransfer: NSObject, URLSessionDataDelegate {
    let output: FileHandle
    let expectedRange: String?
    let rejectHTML: Bool
    let completion: AsyncThrowingStream<Void, Error>.Continuation

    init(_ output: FileHandle, _ range: String?, _ rejectHTML: Bool, _ completion: AsyncThrowingStream<Void, Error>.Continuation) {
        self.output = output
        self.expectedRange = range
        self.rejectHTML = rejectHTML
        self.completion = completion
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse,
              !rejectHTML || http.mimeType != "text/html",
              http.statusCode == (expectedRange == nil ? 200 : 206),
              http.value(forHTTPHeaderField: "Content-Range") == expectedRange else {
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do { try output.write(contentsOf: data) }
        catch { dataTask.cancel(); completion.finish(throwing: error) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        completion.finish(throwing: error)
    }

    static func fetch(_ url: URL, handle: FileHandle, offset: Int64, end: Int64, total: Int64,
                      ranged: Bool, mirror: Bool, canSwitch: Bool) async throws {
        var request = URLRequest(url: url, timeoutInterval: canSwitch ? 10 : 30)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if ranged { request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range") }
        let (events, continuation) = AsyncThrowingStream<Void, Error>.makeStream()
        let delegate = BlockTransfer(handle, ranged ? "bytes \(offset)-\(end)/\(total)" : nil, mirror, continuation)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        let before = try handle.offset()
        task.resume()
        let monitor = Task {
            guard canSwitch && ranged else { return }
            var previous: Int64 = 0
            var slowWindows = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                let current = task.countOfBytesReceived
                let delta = current - previous
                let left = end - offset + 1 - current
                slowWindows = delta < 144_000 ? slowWindows + 1 : 0
                if slowWindows >= 2 && left > 0 && (delta == 0 || left > delta * 2) {
                    task.cancel()
                    return
                }
                previous = current
            }
        }
        defer { monitor.cancel(); session.invalidateAndCancel() }
        // Drain delegate callbacks before allowing a retry to reuse the file.
        let drain = Task { for try await _ in events {} }
        try await withTaskCancellationHandler {
            try await drain.value
        } onCancel: { task.cancel() }
        try Task.checkCancellation()
        let written = Int64(try handle.offset() - before)
        if total > 0 && written != end-offset+1 {
            if written > end-offset+1 { try handle.truncate(atOffset: before) }
            throw URLError(.networkConnectionLost)
        }
    }

    static func merge(_ files: [URL], into destination: URL, total: Int64) async throws {
        let manager = FileManager.default
        if files.count == 1, let file = files.first {
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard total == 0 || size == Int(total) else { throw URLError(.cannotDecodeContentData) }
            try Task.checkCancellation()
            try manager.moveItem(at: file, to: destination)
            return
        }
        // A complete block is durable before its source is released.
        let chunk = total / Int64(files.count)
        let temporary = files[0].deletingLastPathComponent().appendingPathComponent("joined-\(total)-\(files.count)")
        if !manager.fileExists(atPath: temporary.path) {
            try manager.moveItem(at: files[0], to: temporary)
        }
        let writer = try FileHandle(forWritingTo: temporary)
        defer { try? writer.close() }
        let sizeOnDisk = Int64(try writer.seekToEnd())
        guard sizeOnDisk <= total, chunk > 0 else { throw URLError(.cannotDecodeContentData) }
        let committed = sizeOnDisk == total ? files.count : min(files.count - 1, Int(sizeOnDisk / chunk))
        if committed < files.count {
            try writer.truncate(atOffset: UInt64(Int64(committed) * chunk))
        }
        for i in files.indices where i >= committed {
            let file = files[i]
            let reader = try FileHandle(forReadingFrom: file)
            defer { try? reader.close() }
            let boundary = i == files.count - 1 ? total : Int64(i+1) * chunk
            guard try reader.seekToEnd() == UInt64(boundary - Int64(i)*chunk) else { throw URLError(.cannotDecodeContentData) }
            try reader.seek(toOffset: 0)
            while let data = try reader.read(upToCount: 1_048_576), !data.isEmpty {
                try Task.checkCancellation()
                try writer.write(contentsOf: data)
            }
            guard try writer.offset() == UInt64(boundary) else { throw URLError(.cannotDecodeContentData) }
            try writer.synchronize()
            try manager.removeItem(at: file)
        }
        let size = try writer.offset()
        guard total == 0 || size == UInt64(total) else { throw URLError(.cannotDecodeContentData) }
        try writer.close()
        try Task.checkCancellation()
        try manager.moveItem(at: temporary, to: destination)
    }
}

@MainActor private final class ActiveParts {
    var running = Set<Int>()
    private var base: Int64
    init(_ restored: Int64) { base = restored }
    func finish(_ index: Int, _ bytes: Int64) {
        running.remove(index)
        base += bytes
    }
    func sample(_ files: [URL], _ offsets: [Int64]) -> Int64? {
        var result = base
        for i in running {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: files[i].path),
                  let size = attrs[.size] as? NSNumber else { return nil }
            result += size.int64Value - offsets[i]
        }
        return result
    }
}
