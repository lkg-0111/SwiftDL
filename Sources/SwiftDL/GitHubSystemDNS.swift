import SwiftUI
import NetworkExtension

@MainActor
struct GitHubSystemDNS: View {
    @Environment(\.scenePhase) private var phase
    @State private var saved = false
    @State private var enabled = false
    @State private var busy = false
    @State private var error: String?
    @State private var confirmation = false
    private enum Action { case refresh, install, remove }
    private let domains = ["github.com", "githubassets.com", "githubusercontent.com", "github.io", "githubapp.com"]

    var body: some View {
        DisclosureGroup {
            VStack(alignment:.leading, spacing:12) {
                Text(NSLocalizedString("GitHub DNS scope", comment:""))
                Text(domains.joined(separator:" · ")).font(.footnote).foregroundStyle(.secondary)
                Text("https://dns.alidns.com/dns-query").font(.footnote).textSelection(.enabled)
                if saved && !enabled {
                    Text(NSLocalizedString("Enable SwiftDL DNS in Settings",comment:"")).bold()
                }
                if let error { Text(error).foregroundStyle(.red) }
                HStack {
                    Button(saved ? NSLocalizedString("Remove DNS",comment:"") : NSLocalizedString("Set up DNS",comment:""),
                           role:saved ? .destructive : nil) { confirmation = true }
                        .buttonStyle(.bordered)
                    Spacer()
                    if busy { ProgressView() }
                    Button { Task { await perform(.refresh) } } label: {
                        Image(systemName:"arrow.clockwise")
                    }.accessibilityLabel(NSLocalizedString("Retry",comment:""))
                }.disabled(busy)
            }.font(.subheadline).padding(.top,10)
        } label: {
            Label("Safari · GitHub DNS",systemImage:enabled ? "checkmark.shield.fill" : "network")
        }
        .confirmationDialog(saved ? NSLocalizedString("Remove DNS",comment:"") : NSLocalizedString("Set up DNS",comment:""),
                            isPresented:$confirmation,titleVisibility:.visible) {
            if saved {
                Button(NSLocalizedString("Remove DNS",comment:""), role:.destructive) { Task { await perform(.remove) } }
            } else {
                Button(NSLocalizedString("Set up DNS",comment:"")) { Task { await perform(.install) } }
            }
        } message: { Text(NSLocalizedString("GitHub DNS scope",comment:"")) }
        .task { await perform(.refresh) }
        .onChange(of:phase) { _, next in
            if next == .active { Task { await perform(.refresh) } }
        }
    }

    private func perform(_ action: Action) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let manager = NEDNSSettingsManager.shared()
        do {
            try await manager.loadFromPreferences()
            switch action {
            case .refresh: break
            case .install:
                let config = NEDNSOverHTTPSSettings(servers:["223.5.5.5","223.6.6.6"])
                config.serverURL = URL(string:"https://dns.alidns.com/dns-query")
                config.matchDomains = domains
                manager.localizedDescription = "SwiftDL · GitHub DNS"
                manager.dnsSettings = config
                try await manager.saveToPreferences()
                try await manager.loadFromPreferences()
            case .remove:
                try await manager.removeFromPreferences()
                try await manager.loadFromPreferences()
            }
            saved = manager.dnsSettings != nil
            enabled = saved && manager.isEnabled
            error = nil
        } catch {
            self.error = error.localizedDescription
            enabled = false
        }
    }
}
