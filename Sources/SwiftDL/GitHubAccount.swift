import WebKit
import Network
import SafariServices
import SwiftUI
import Security

private enum GHKeychain {
    static var query: [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:"app.swiftdl.Downloader.github",
         kSecAttrAccount as String:"api.github.com"]
    }

    static func read() -> String? {
        var options = query
        options[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(options as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data:data, encoding:.utf8)
    }

    static func save(_ token: String?) throws {
        let status: OSStatus
        if let token {
            let fields: [String:Any] = [
                kSecValueData as String:Data(token.utf8),
                kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            ]
            let result = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
            status = result == errSecItemNotFound
                ? SecItemAdd(query.merging(fields) { _,new in new } as CFDictionary, nil) : result
        } else {
            status = SecItemDelete(query as CFDictionary)
            if status == errSecItemNotFound { return }
        }
        guard status == errSecSuccess else { throw GHFailure(NSLocalizedString("Could not update Keychain. Check signing or container permissions.", comment: "")) }
    }
}

@MainActor
private final class GitHubSession {
    var current: GitHubDeviceLogin.Credential
    var persist: Bool
    private var pending: Task<String,Error>?
    private var invalidated = false

    init(_ credential: GitHubDeviceLogin.Credential, persist: Bool) {
        current = credential
        self.persist = persist
    }

    func invalidate() {
        invalidated = true
        pending?.cancel()
    }

    func access() async throws -> String {
        guard !invalidated else { throw CancellationError() }
        if let pending { return try await pending.value }
        guard current.needsRenewal else { return current.access }
        let task = Task { @MainActor in
            defer { pending = nil }
            let id = Bundle.main.object(forInfoDictionaryKey:"GitHubOAuthClientID") as? String ?? ""
            let routes = try? GitHubLoginRoutes()
            defer { routes?.stop() }
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            if let proxy = await routes?.configuration() { config.proxyConfigurations = [proxy] }
            let session = URLSession(configuration:config,delegate:GHNoRedirect(),delegateQueue:nil)
            defer { session.invalidateAndCancel() }
            let next = try await GitHubDeviceLogin(clientID:id,session:session).renew(current)
            try Task.checkCancellation()
            guard !invalidated else { throw CancellationError() }
            current = next
            if persist { try GHKeychain.save(next.stored) }
            return next.access
        }
        pending = task
        return try await task.value
    }
}

@MainActor
final class GHAccount: ObservableObject {
    struct User: Decodable, Sendable {
        let login: String
        let name: String?
    }
    @Published private(set) var user: User?
    @Published var message: String?
    @Published private(set) var busy = false
    private(set) var api = GHAPI()
    private var credentials: GitHubSession?
    var promptAfterLogin = false
    private var restored = false
    private var remembered = false

    func restore() async {
        guard !busy else { return }
        if let credentials {
            guard credentials.current.needsRenewal else { return }
            do { _ = try await credentials.access() }
            catch { if self.credentials === credentials { message = error.localizedDescription } }
            return
        }
        guard !restored else { return }
        restored = true
        guard let saved = GHKeychain.read() else { return }
        remembered = true
        await login(saved, remember:true, restoring:true)
        if user == nil { restored = false }
    }

    func login(_ value: String, remember: Bool, restoring: Bool = false, official: Bool = false) async {
        guard !busy else { return }
        let token = value.trimmingCharacters(in:.whitespacesAndNewlines)
        guard official || restoring || token.range(of: #"^(github_pat_|ghp_)[A-Za-z0-9_]+$"#, options:.regularExpression) != nil else {
            message = NSLocalizedString("Use a GitHub personal access token, not your password.", comment: "")
            return
        }
        restored = true
        busy = true
        message = nil
        defer { busy = false }
        do {
            let session = GitHubSession(try GitHubDeviceLogin.Credential.decode(token), persist:restoring)
            let client = GHAPI(resolve:{ try await session.access() })
            let verified: User
            do { verified = try await client.get("user") }
            catch where GitHubDeviceLogin.transient(error) {
                try await Task.sleep(for:.seconds(2))
                verified = try await client.get("user")
            }
            try Task.checkCancellation()
            if !restoring && (remember || remembered) { try GHKeychain.save(remember ? session.current.stored : nil) }
            session.persist = remember
            credentials?.invalidate()
            credentials = session
            promptAfterLogin = !restoring
            remembered = remember
            api = client
            user = verified
        } catch { message = error.localizedDescription }
    }

    func logout() {
        message = nil
        credentials?.invalidate()
        credentials = nil
        promptAfterLogin = false
        api = GHAPI()
        user = nil
        if remembered {
            do { try GHKeychain.save(nil); remembered = false }
            catch { message = NSLocalizedString("Signed out, but the token could not be removed from Keychain. Revoke it on GitHub.", comment: "") }
        }
    }

    var hasSavedToken: Bool { remembered }
}

struct GHAccountSheet: View {
    @ObservedObject var account: GHAccount
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    private var clientID: String {
        (Bundle.main.object(forInfoDictionaryKey:"GitHubOAuthClientID") as? String ?? "")
            .trimmingCharacters(in:.whitespacesAndNewlines)
    }
    @State private var attemptID: UUID?
    private var authorizing: Bool { attemptID != nil }
    @State private var code: String?
    @State private var browser = false
    @StateObject private var filler = DeviceCodeFiller()
    @State private var loginProxy: ProxyConfiguration?
    @State private var reconnecting = false
    @State private var expires = Date()
    @Environment(\.openURL) private var openURL
    @State private var remember = true
    @State private var writePublic = false

    private func copyCode(_ code: String) {
        guard expires > Date() else { return }
        UIPasteboard.general.setItems([["public.utf8-plain-text":code]],
            options:[.localOnly:true, .expirationDate:expires])
    }

    private func openVerification(_ code: String, external: Bool = false) {
        copyCode(code)
        if external { openURL(GitHubDeviceLogin.verificationURL) }
        else { browser = true }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let user = account.user {
                    Section {
                        Label(user.name ?? user.login, systemImage:"person.crop.circle.fill")
                        Text("@" + user.login).foregroundStyle(.secondary)
                        Text(account.hasSavedToken ? NSLocalizedString("Saved in Keychain on this device", comment: "") : NSLocalizedString("This session only", comment: ""))
                        Button(NSLocalizedString("Sign out", comment: ""),role:.destructive) {
                            account.logout()
                            if account.message == nil { dismiss() }
                        }
                    }
                } else {
                    Section {
                        if authorizing {
                            if let code {
                                HStack {
                                    Text(code).font(.title.monospaced()).textSelection(.enabled)
                                    Spacer()
                                    Text(timerInterval:min(Date.now,expires)...expires, countsDown:true)
                                        .monospacedDigit().frame(width:70)
                                }
                                if reconnecting {
                                    Label(NSLocalizedString("Reconnecting to GitHub…", comment:""),systemImage:"wifi.exclamationmark")
                                        .font(.footnote).foregroundStyle(.orange)
                                }
                                Button { openVerification(code,external:true) } label: {
                                    Label("github.com/login/device", systemImage:"safari")
                                }
                                Button(NSLocalizedString("Copy code and open GitHub", comment:"")) {
                                    openVerification(code)
                                }
                            } else {
                                HStack {
                                    ProgressView()
                                    Text(reconnecting
                                         ? NSLocalizedString("Reconnecting to GitHub…",comment:"")
                                         : NSLocalizedString("Requesting device code…",comment:""))
                                }
                            }
                            Button(NSLocalizedString("Cancel", comment:""), role:.cancel) {
                                attemptID = nil
                                code = nil
                            }
                        } else {
                            Toggle(NSLocalizedString("Save in Keychain", comment: ""),isOn:$remember)
                            if !clientID.isEmpty {
                                Toggle("Star & Fork", isOn:$writePublic)
                                Text(NSLocalizedString("GitHub requires public repository write access for Star and Fork.", comment:"")).font(.footnote).foregroundStyle(.secondary)
                            }
                            if !clientID.isEmpty {
                                Button {
                                    account.message = nil
                                    code = nil
                                    loginProxy = nil
                                    reconnecting = false
                                    browser = false
                                    attemptID = UUID()
                                } label: {
                                    Label(account.message == nil ? NSLocalizedString("Sign in to GitHub", comment:"") : NSLocalizedString("Retry", comment:""), systemImage:"safari")
                                }
                            }
                        }
                    }
                    if !authorizing {
                        DisclosureGroup(NSLocalizedString("Personal access token", comment:"")) {
                            Link(NSLocalizedString("Create a fine-grained token on GitHub", comment: ""), destination:URL(string:"https://github.com/settings/personal-access-tokens/new")!)
                            SecureField("github_pat_…",text:$token)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            Text(NSLocalizedString("Grant access only to required repositories. Private code needs read access to Contents. Avoid saving tokens in LiveContainer.", comment: "")).font(.footnote).foregroundStyle(.secondary)
                            Button {
                                let value = token
                                token = ""
                                Task {
                                    await account.login(value,remember:remember)
                                    if account.user != nil { dismiss() }
                                }
                            } label: {
                                HStack { Spacer(); if account.busy { ProgressView() } else { Text(NSLocalizedString("Verify and sign in", comment: "")).bold() }; Spacer() }
                            }.disabled(token.isEmpty || account.busy)
                        }
                    }
                    if account.hasSavedToken && !authorizing {
                        Button(NSLocalizedString("Remove saved token", comment: ""),role:.destructive) { account.logout() }
                    }
                }
                if let message = account.message { Text(message).foregroundStyle(.red) }
                Link("GitHub OAuth Apps", destination:URL(string:"https://github.com/settings/applications")!)
                Link(NSLocalizedString("Manage or revoke GitHub tokens", comment: ""),destination:URL(string:"https://github.com/settings/personal-access-tokens")!)
            }
            .disabled(account.busy)
            .navigationTitle(NSLocalizedString("GitHub account", comment: "")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button(NSLocalizedString("Done", comment: "")) { dismiss() }.disabled(account.busy) } }
        }.interactiveDismissDisabled(account.busy)
        .sheet(isPresented:$browser) {
            if let loginProxy {
                NavigationStack {
                    RoutedLoginPage(filler:filler, proxy:loginProxy)
                        .safeAreaInset(edge:.top,spacing:0) {
                            if let code {
                                HStack(spacing:12) {
                                    Text(code).font(.title3.monospaced().bold())
                                        .lineLimit(1).minimumScaleFactor(0.65).textSelection(.enabled)
                                    Button { copyCode(code) } label: {
                                        Image(systemName:"doc.on.doc")
                                    }.accessibilityLabel(NSLocalizedString("Copy", comment:""))
                                    Spacer(minLength:0)
                                    Button {
                                        filler.fill(code, expires:expires)
                                    } label: {
                                        if filler.filled {
                                            Image(systemName:"checkmark").accessibilityLabel(NSLocalizedString("Done",comment:""))
                                        } else {
                                            Text(NSLocalizedString("Fill code",comment:"")).lineLimit(1).minimumScaleFactor(0.7)
                                        }
                                    }
                                    .buttonStyle(.borderedProminent).controlSize(.small)
                                    .disabled(filler.busy)
                                    Text(timerInterval:min(Date.now,expires)...expires,countsDown:true)
                                        .font(.footnote.monospacedDigit()).frame(width:60)
                                }
                                .padding(.horizontal).padding(.vertical,10).background(.regularMaterial)
                                if filler.failed {
                                    Text(NSLocalizedString("Open the eight boxes on GitHub, then tap Fill code again.",comment:""))
                                        .font(.footnote).padding(.horizontal).padding(.bottom,6)
                                }
                            }
                        }
                        .navigationTitle("github.com")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement:.cancellationAction) {
                                Button(NSLocalizedString("Done",comment:"")) { browser = false }
                            }
                            ToolbarItem(placement:.primaryAction) {
                                Button {
                                    browser = false
                                    if let code { openVerification(code,external:true) }
                                } label: { Label("Safari",systemImage:"safari") }
                            }
                        }
                }
            } else {
                GitHubVerificationBrowser { browser = false }
            }
        }
        .task(id:attemptID) { [id = attemptID] in
            guard let id, id == attemptID else { return }
            let routes = try? GitHubLoginRoutes()
            defer { routes?.stop() }
            let proxy = await routes?.configuration()
            guard !Task.isCancelled, attemptID == id else { return }
            loginProxy = proxy
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForResource = 25
            config.urlCache = nil
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            if let proxy { config.proxyConfigurations = [proxy] }
            let session = URLSession(configuration:config, delegate:GHNoRedirect(), delegateQueue:nil)
            defer { session.invalidateAndCancel() }
            let flow = GitHubDeviceLogin(clientID:clientID,session:session)
            do {
                let challenge = try await flow.begin(writePublic:writePublic, fallback:GHAPI.session) {
                    if attemptID == id { reconnecting = true }
                }
                try Task.checkCancellation()
                guard attemptID == id else { return }
                reconnecting = false
                expires = Date().addingTimeInterval(TimeInterval(challenge.expires_in))
                code = challenge.user_code
                openVerification(challenge.user_code)
                let credential = try await flow.authorize(for:challenge) { connected in
                    if attemptID == id { reconnecting = !connected }
                }
                try Task.checkCancellation()
                guard attemptID == id else { return }
                browser = false
                await account.login(try credential.stored, remember:remember, official:true)
            } catch {
                guard !Task.isCancelled, attemptID == id else { return }
                let detail = (error as? URLError).map { "\($0.localizedDescription) (\($0.errorCode))" } ?? error.localizedDescription
                account.message = code == nil ? NSLocalizedString("Device code unavailable.",comment:"") + " " + detail : detail
            }
            guard attemptID == id else { return }
            browser = false
            loginProxy = nil
            code = nil
            reconnecting = false
            attemptID = nil
            if account.user != nil { dismiss() }
        }
    }
}

private struct GitHubVerificationBrowser: UIViewControllerRepresentable {
    let close: () -> Void

    @MainActor final class Coordinator: NSObject, @preconcurrency SFSafariViewControllerDelegate {
        let close: () -> Void
        init(close: @escaping () -> Void) { self.close = close }
        func safariViewController(_ controller: SFSafariViewController, didCompleteInitialLoad didLoadSuccessfully: Bool) {
            if !didLoadSuccessfully { close() }
        }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { close() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(close:close) }
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url:GitHubDeviceLogin.verificationURL)
        controller.delegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

@MainActor
private final class DeviceCodeFiller: ObservableObject {
    weak var web: WKWebView?
    @Published var busy = false
    @Published var filled = false
    @Published var failed = false
    private var generation = UUID()

    func reset() {
        generation = UUID()
        busy = false
        filled = false
        failed = false
    }

    func fill(_ code: String, expires: Date) {
        guard !busy, let web, expires > Date() else { return }
        reset()
        busy = true
        let current = generation
        Task {
            let result = try? await web.callAsyncJavaScript(Self.script, arguments:["code":code],
                                                           in:nil, contentWorld:.defaultClient)
            guard generation == current, self.web === web else { return }
            busy = false
            filled = result as? Bool == true
            failed = !filled
        }
    }

    // Only the main-frame GitHub device flow, never a password or two-factor form.
    static let script = #"""
    if (location.origin !== "https://github.com" ||
        !/^\/login\/device(?:\/verify)?\/?$/.test(location.pathname)) return false;
    const digits = code.replace(/-/g, "").toUpperCase();
    if (!/^[A-Z0-9]{8}$/.test(digits)) return false;
    const boxes = Array.from(document.querySelectorAll("input")).filter(field =>
        ["text", "tel"].includes(field.type) && !field.disabled && !field.readOnly &&
        field.getClientRects().length && !field.closest("[hidden], [inert]"));
    if (boxes.length !== 8 || boxes.some(field => field.form !== boxes[0].form)) return false;
    if (boxes[0].form && new URL(boxes[0].form.action, location.href).origin !== location.origin) return false;
    const set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value").set;
    for (const [index, box] of boxes.entries()) {
        set.call(box, digits[index]);
        box.dispatchEvent(new InputEvent("input", {bubbles:true, data:digits[index], inputType:"insertText"}));
        box.dispatchEvent(new Event("change", {bubbles:true}));
    }
    await new Promise(resolve => setTimeout(resolve, 100));
    return boxes.every((box, i) => box.isConnected && box.value.toUpperCase() === digits[i]);
    """#
}

private struct RoutedLoginPage: View {
    let filler: DeviceCodeFiller
    let proxy: ProxyConfiguration
    @State private var attempt = 0
    @State private var loading = true
    @State private var failure: String?

    var body: some View {
        ZStack {
            if let failure {
                VStack(spacing:18) {
                    Text(failure).multilineTextAlignment(.center)
                    Button(NSLocalizedString("Retry",comment:"")) {
                        attempt += 1
                        loading = true
                        self.failure = nil
                    }.buttonStyle(.borderedProminent)
                }.padding()
            } else {
                LoginWebView(filler:filler,proxy:proxy,loading:$loading,failure:$failure).id(attempt)
                if loading { ProgressView().allowsHitTesting(false) }
            }
        }
    }
}

private struct LoginWebView: UIViewRepresentable {
    let filler: DeviceCodeFiller
    let proxy: ProxyConfiguration
    @Binding var loading: Bool
    @Binding var failure: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let store = WKWebsiteDataStore.nonPersistent()
        store.proxyConfigurations = [proxy]
        config.websiteDataStore = store
        let web = WKWebView(frame:.zero, configuration:config)
        filler.web = web
        web.navigationDelegate = context.coordinator
        web.load(URLRequest(url:GitHubDeviceLogin.verificationURL,timeoutInterval:20))
        return web
    }
    func updateUIView(_ web: WKWebView,context: Context) {}
    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.navigationDelegate = nil
        web.stopLoading()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let page: LoginWebView
        init(_ page: LoginWebView) { self.page = page }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = navigationAction.request.url, url.scheme == "https",
                  url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return .cancel }
            if navigationAction.targetFrame?.isMainFrame == false { return .allow }
            return url.host?.lowercased() == "github.com" ? .allow : .cancel
        }
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            page.filler.reset()
            page.loading = false
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as? URLError)?.code != .cancelled { page.failure = error.localizedDescription }
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if (error as? URLError)?.code != .cancelled { page.failure = error.localizedDescription }
        }
    }
}
