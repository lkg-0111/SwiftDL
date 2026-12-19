import SwiftUI

private struct GHLoad<Value: Sendable, Content: View>: View {
    let fetch: () async throws -> Value
    @ViewBuilder let content: (Value) -> Content
    @State private var value: Value?
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        Group {
            if let value { content(value) }
            else if let error {
                ContentUnavailableView {
                    Label(NSLocalizedString("Unable to load", comment: ""), systemImage: "exclamationmark.icloud")
                } description: { Text(error) } actions: {
                    Button(NSLocalizedString("Retry", comment: "")) { attempt += 1 }.buttonStyle(.bordered)
                }
            } else { ProgressView(NSLocalizedString("Connecting to GitHub", comment: "")) }
        }
        .task(id: attempt) {
            guard value == nil else { return }
            error = nil
            do {
                let result = try await fetch()
                try Task.checkCancellation()
                value = result
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

private struct GHRepoLabel: View {
    let repo: GHRepo
    var starDelta = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(repo.full_name).font(.headline).foregroundStyle(.primary)
            if let info = repo.description { Text(info).lineLimit(3).font(.subheadline) }
            HStack {
                if repo.private { Image(systemName:"lock.fill").accessibilityLabel(NSLocalizedString("Private repository", comment: "")) }
                Label(max(0, repo.stargazers_count + starDelta).formatted(), systemImage: "star.fill")
                if let lang = repo.language { Text(lang) }
                Spacer()
                Label(repo.default_branch, systemImage: "arrow.triangle.branch").lineLimit(1)
            }.font(.subheadline).foregroundStyle(.secondary)
        }.padding(.vertical, 5)
    }
}

private struct GHDownload: View {
    @ObservedObject var store: DownloadStore
    let url: URL
    let name: String
    let bytes: Int64?
    @EnvironmentObject private var account: GHAccount
    @State private var confirming = false
    @State private var checking = false
    @State private var blocked = false

    private func prepare() async {
        guard account.user != nil else { confirming = true; return }
        checking = true
        defer { checking = false }
        let parts = url.pathComponents.dropFirst().prefix(2)
        do {
            let repo: GHRepo = try await GHAPI().get("repos/" + parts.joined(separator:"/"))
            guard !repo.private && repo.visibility == "public" else { blocked = true; return }
            confirming = true
        } catch { blocked = true }
    }

    var body: some View {
        Button { Task { await prepare() } } label: {
            if let bytes {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(name).foregroundStyle(.primary).multilineTextAlignment(.leading)
                        if bytes > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Image(systemName: "arrow.down.circle.fill").font(.title2)
                }
            } else { Label(NSLocalizedString("Download original", comment: ""), systemImage: "arrow.down.circle") }
        }
        .disabled(checking)
        .overlay { if checking { ProgressView() } }
        .alert(NSLocalizedString("Could not verify that this repository is public", comment: ""), isPresented:$blocked) {
            Button(NSLocalizedString("OK", comment: ""),role:.cancel) {}
        } message: {
            Text(NSLocalizedString("Only public repositories can be downloaded. Private files are never sent to mirrors or Aria2.", comment: ""))
        }
        .confirmationDialog(name, isPresented: $confirming, titleVisibility: .visible) {
            Button(NSLocalizedString("Add to queue", comment: "")) { store.enqueueGitHub(url) }
            Button(NSLocalizedString("Cancel", comment: ""), role: .cancel) {}
        } message: {
            Text((store.aria2Endpoint.isEmpty ? NSLocalizedString("On this device", comment: "") : NSLocalizedString("Save on the Aria2 device", comment: "")) +
                 (store.githubAccelerationEnabled ? NSLocalizedString(" · Third-party mirrors may be used", comment: "") : NSLocalizedString(" · Direct from GitHub", comment: "")))
        }
    }
}

struct GitHubHome: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ObservedObject var store: DownloadStore
    @EnvironmentObject private var account: GHAccount
    @State private var showAccount = false
    @State private var invite = false
    @Environment(\.openURL) private var openProject
    @Environment(\.scenePhase) private var phase
    @State private var path: [GitHubRoute] = []
    @State private var input = ""
    @State private var authors: [GHAuthor] = []
    @State private var authorError = false
    @State private var results: [GHRepo] = []
    @State private var total = 0
    @State private var busy = false
    @State private var error: String?
    @State private var page = 1
    @State private var refresh = 0
    @FocusState private var focused: Bool
    @AppStorage("githubRecent") private var recent = ""

    private var term: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var history: [String] { recent.split(separator: "\n").map(String.init) }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField(NSLocalizedString("Author, repository or link", comment: ""), text: $input)
                            .focused($focused).textInputAutocapitalization(.never)
                            .autocorrectionDisabled().submitLabel(.search).onSubmit { open() }
                        if !input.isEmpty {
                            Button { input = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }.accessibilityLabel(NSLocalizedString("Clear", comment: ""))
                        } else {
                            PasteButton(payloadType: String.self) { values in
                                if let first = values.first {
                                    input = first
                                    if GitHubRoute.parse(first) != nil { open() }
                                }
                            }.labelStyle(.iconOnly)
                        }
                    }
                    .buttonStyle(.plain).padding(.horizontal, 15).frame(minHeight: 52)
                    .modifier(AdaptiveGlassCapsule())
                }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                if term.isEmpty {
                    Section {
                        Button { showAccount = true } label: {
                            HStack {
                                Label(account.user.map { "@" + $0.login } ?? NSLocalizedString("Sign in to GitHub", comment: ""),systemImage:"person.crop.circle")
                                Spacer()
                                if account.busy { ProgressView() }
                                else { Image(systemName:"chevron.right").foregroundStyle(.tertiary) }
                            }
                        }
                        if account.user != nil {
                            NavigationLink(value: GitHubRoute.library(false)) { Label(NSLocalizedString("My repositories", comment: ""),systemImage:"folder") }
                            NavigationLink(value: GitHubRoute.library(true)) { Label(NSLocalizedString("Starred", comment: ""),systemImage:"star") }
                        }
                    }
                    if !history.isEmpty {
                        Section {
                            ForEach(history, id: \.self) { name in
                                NavigationLink(value: GitHubRoute.repository(name)) { Label(name, systemImage: "clock") }
                            }
                        } header: { HStack { Text(NSLocalizedString("Recently viewed", comment: "")); Spacer(); Button(NSLocalizedString("Clear", comment: "")) { recent = "" } } }
                    }
                    Section(NSLocalizedString("Explore open source", comment: "")) {
                        ForEach(["swiftlang/swift","apple/swift-nio","aria2/aria2"], id: \.self) { name in
                            NavigationLink(value: GitHubRoute.repository(name)) { Label(name, systemImage: "book.closed") }
                        }
                    }
                    Section {
                        Toggle(isOn: $store.githubAccelerationEnabled) {
                            Label(NSLocalizedString("Download mirrors", comment: ""), systemImage: "hare.fill")
                        }
                    } footer: {
                        if sizeClass == .regular {
                            Text(NSLocalizedString("Mirrors apply to source and release downloads. Browsing and search use the GitHub API.", comment: ""))
                        }
                    }
                } else if let route = GitHubRoute.parse(term) {
                    NavigationLink(value: route) {
                        if case .author(let login) = route {
                            Label(String(format: NSLocalizedString("View repositories by @%1$@", comment: ""), String(describing: login)), systemImage:"person.crop.circle")
                        } else {
                            Label(NSLocalizedString("Open GitHub link", comment: ""), systemImage: "arrow.up.right")
                        }
                    }
                } else {
                    if !authors.isEmpty {
                        Section(NSLocalizedString("Users and organizations", comment: "")) {
                            ForEach(authors) { author in
                                NavigationLink(value: GitHubRoute.author(author.login)) {
                                    Label(author.login, systemImage: author.type == "Organization" ? "building.2" : "person.crop.circle")
                                }
                            }
                        }
                    } else if authorError {
                        NavigationLink(value: GitHubRoute.author(term)) {
                            Label(String(format: NSLocalizedString("User search unavailable. Try @%1$@", comment: ""), String(describing: term)),systemImage:"person.crop.circle")
                        }
                    }
                    if !results.isEmpty { Text(NSLocalizedString("Repositories", comment: "")).font(.headline) }
                    ForEach(results) { repo in
                        NavigationLink(value: GitHubRoute.repository(repo.full_name)) { GHRepoLabel(repo: repo) }
                    }
                    if busy { ProgressView().frame(maxWidth: .infinity) }
                    else if let error {
                        Text(error)
                        Button(NSLocalizedString("Retry", comment: "")) { refresh += 1 }
                    } else if results.isEmpty && authors.isEmpty && !authorError {
                        ContentUnavailableView.search(text: term)
                    } else if page * 20 < min(total,1000) {
                        Button(NSLocalizedString("Load more", comment: "")) { page += 1 }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("GitHub")
            .navigationBarTitleDisplayMode(sizeClass == .compact && UIDevice.current.userInterfaceIdiom == .pad ? .inline : .automatic)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button(account.user == nil ? NSLocalizedString("Sign in to GitHub", comment: "") : NSLocalizedString("Manage account", comment: "")) { showAccount = true }
                        Toggle(NSLocalizedString("Download mirrors", comment: ""), isOn: $store.githubAccelerationEnabled)
                        Toggle(NSLocalizedString("High-speed mode", comment: ""), isOn: $store.githubBoostEnabled)
                    } label: { Label(NSLocalizedString("Download settings", comment: ""), systemImage: "slider.horizontal.3") }
                }
            }
            .navigationDestination(for: GitHubRoute.self) { route in
                destination(route).id(route).navigationBarTitleDisplayMode(.inline)
            }
            .onChange(of: input) {
                authors = []; authorError = false
                results = []; page = 1; total = 0; error = nil
                busy = !term.isEmpty && GitHubRoute.parse(term) == nil
            }
            .task(id: "\(refresh):\(term)") {
                let query = term
                guard query.range(of: #"^[a-zA-Z0-9-]{1,39}$"#, options: .regularExpression) != nil else { return }
                do {
                    try await Task.sleep(for: .milliseconds(550))
                    let matches = try await account.api.authors(query)
                    try Task.checkCancellation()
                    authors = matches
                    authorError = false
                } catch { if !Task.isCancelled { authorError = true } }
            }
            .task(id: "\(refresh):\(page):\(term)") { await search() }
        }
        .environmentObject(account)
        .sheet(isPresented:$showAccount, onDismiss: {
            guard account.promptAfterLogin, let login = account.user?.login else { return }
            account.promptAfterLogin = false
            Task {
                let status = try? await account.api.perform(.status,repo:SwiftDLProject.repository)
                guard status == nil, login == account.user?.login, !showAccount else { return }
                invite = true
            }
        }) { GHAccountSheet(account:account) }
        .alert(SwiftDLProject.title,isPresented:$invite) {
            Button("Star") {
                let api = account.api
                Task {
                    do { _ = try await api.perform(.star,repo:SwiftDLProject.repository) }
                    catch { openProject(SwiftDLProject.url) }
                }
            }
            Button(SwiftDLProject.skip,role:.cancel) {}
        } message: { Text(SwiftDLProject.repository) }
        .onChange(of:phase) { _, next in
            if next == .active { Task { await account.restore() } }
        }
        .task { await account.restore() }
        .onChange(of:account.user?.login) {
            path = []
            input = ""
            results = []
            error = nil
            page = 1
            refresh += 1
        }
    }

    private func open() {
        focused = false
        if let route = GitHubRoute.parse(term) { path.append(route) }
        else if results.isEmpty && !busy { refresh += 1 }
    }

    private func search() async {
        let query = term
        guard !query.isEmpty, GitHubRoute.parse(query) == nil else { return }
        if query.contains("://") || query.lowercased().hasPrefix("github.com/") {
            error = NSLocalizedString("Enter a public GitHub repository link or search by name.", comment: ""); busy = false; return
        }
        busy = true; error = nil
        defer { if !Task.isCancelled { busy = false } }
        do {
            try await Task.sleep(for: .milliseconds(600))
            let response: GHSearch = try await account.api.get("search/repositories",
                ["q":query,"per_page":"20","page":String(page)])
            try Task.checkCancellation()
            if page == 1 { results = [] }
            for item in response.items where !results.contains(where: { $0.id == item.id }) { results.append(item) }
            total = response.total_count
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    @ViewBuilder private func destination(_ route: GitHubRoute) -> some View {
        switch route {
        case .author(let login):
            GHLibrary(starred:false, author:login)
        case .library(let starred):
            GHLibrary(starred:starred)
        case .repository(let name):
            GHLoad(fetch: { () async throws -> GHRepo in try await account.api.get("repos/" + name) }) { repo in
                List {
                    GHRepoActions(repo: repo)
                    Section {
                        NavigationLink(value: GitHubRoute.folder(repo.full_name, repo.default_branch, "")) {
                            Label(NSLocalizedString("Browse code", comment: ""), systemImage: "folder")
                        }
                        NavigationLink(value: GitHubRoute.branches(repo.full_name)) {
                            Label(NSLocalizedString("Switch branch", comment: ""), systemImage: "arrow.triangle.branch")
                        }
                        NavigationLink(value: GitHubRoute.releases(repo.full_name,nil)) {
                            Label("Releases", systemImage: "shippingbox")
                        }
                        if let url = URL(string: "https://github.com/\(repo.full_name)/archive/refs/heads/\(repo.default_branch).zip") {
                            GHDownload(store:store,url:url,name:NSLocalizedString("Download source ZIP", comment: ""),bytes:0)
                        }
                    }
                    Toggle(NSLocalizedString("Download mirrors", comment: ""), isOn: $store.githubAccelerationEnabled)
                }
                .onAppear {
                    guard !repo.private, repo.visibility == "public" else { return }
                    recent = ([repo.full_name] + history.filter { $0 != repo.full_name }).prefix(8).joined(separator:"\n")
                }
            }.navigationTitle(String(name.split(separator:"/").last.map(String.init) ?? NSLocalizedString("Repositories", comment: "")))
        case .branches(let repo):
            GHLoad(fetch: { () async throws -> [GHBranch] in
                try await account.api.get("repos/" + repo + "/branches", ["per_page":"100"])
            }) { branches in
                List(branches, id: \.name) { branch in
                    NavigationLink(value: GitHubRoute.folder(repo,branch.name,"")) {
                        Label(branch.name, systemImage: "arrow.triangle.branch")
                    }
                }
            }.navigationTitle(NSLocalizedString("Branches", comment: ""))
        case let .folder(repo, ref, folder):
            GHLoad(fetch: { () async throws -> [GHEntry] in
                try await account.api.get("repos/\(repo)/contents" + (folder.isEmpty ? "" : "/" + folder), ["ref":ref])
            }) { files in
                List {
                    Section(ref) {
                        ForEach(files.sorted { ($0.type != "dir" ? 1 : 0, $0.name) < ($1.type != "dir" ? 1 : 0, $1.name) }) { entry in
                            let dir = entry.type == "dir"
                            NavigationLink(value: dir ? GitHubRoute.folder(repo,ref,entry.path) : .file(repo,ref,entry.path)) {
                                Label(entry.name, systemImage: dir ? "folder.fill" : "doc.text")
                            }
                        }
                    }
                }
            }.navigationTitle(String(folder.split(separator:"/").last.map(String.init) ?? NSLocalizedString("Code", comment: "")))
        case let .file(repo, ref, file):
            GHLoad(fetch: { try await account.api.source(repo,ref,file) }) { text in
                ScrollView([.horizontal,.vertical]) {
                    Text(verbatim:text).font(.system(.subheadline, design:.monospaced))
                        .textSelection(.enabled).fixedSize().padding()
                }
            }.navigationTitle(String(file.split(separator:"/").last.map(String.init) ?? NSLocalizedString("Source file", comment: "")))
                .toolbar {
                    ToolbarItem(placement:.topBarTrailing) {
                        let url = URL(string:"https://raw.githubusercontent.com")!.appendingPathComponent(repo + "/" + ref + "/" + file)
                        GHDownload(store:store,url:url,name:url.lastPathComponent,bytes:nil)
                    }
                }
        case let .releases(repo,tag):
            GHReleases(store:store,repo:repo,tag:tag)
        }
    }
}

private struct GHLibrary: View {
    @EnvironmentObject private var account: GHAccount
    let starred: Bool
    var author: String? = nil
    @State private var page = 1

    var body: some View {
        GHLoad(fetch: { () async throws -> [GHRepo] in
            let endpoint = author.map { "users/\($0)/repos" } ?? (starred ? "user/starred" : "user/repos")
            return try await account.api.get(endpoint,
                ["sort":starred ? "created" : "updated", "per_page":"30", "page":String(page)])
        }) { repos in
            List {
                if repos.isEmpty { Text(NSLocalizedString("No accessible repositories", comment: "")) }
                ForEach(repos) { repo in
                    NavigationLink(value:GitHubRoute.repository(repo.full_name)) { GHRepoLabel(repo:repo) }
                }
                if page > 1 { Button(NSLocalizedString("Previous page", comment: "")) { page -= 1 } }
                if repos.count == 30 { Button(NSLocalizedString("Next page", comment: "")) { page += 1 } }
            }
        }.id(page).navigationTitle(author ?? (starred ? NSLocalizedString("Starred", comment: "") : NSLocalizedString("My repositories", comment: "")))
    }
}

private struct GHReleases: View {
    @EnvironmentObject private var account: GHAccount
    @ObservedObject var store: DownloadStore
    let repo: String
    let tag: String?
    @State private var page = 1

    var body: some View {
        GHLoad(fetch: { () async throws -> [GHRelease] in
            let base = "repos/\(repo)/releases"
            if let tag { return [try await account.api.get(base + "/tags/" + tag)] }
            return try await account.api.get(base, ["page":String(page),"per_page":"10"])
        }) { releases in
            List {
                Toggle(NSLocalizedString("Download mirrors", comment: ""), isOn:$store.githubAccelerationEnabled)
                if releases.isEmpty { Text(NSLocalizedString("No releases yet", comment: "")) }
                ForEach(releases) { release in
                    Section {

                        ForEach(release.assets) { asset in
                            GHDownload(store:store,url:asset.browser_download_url,name:asset.name,bytes:asset.size)
                        }
                        let archive = URL(string:"https://github.com")!.appendingPathComponent(repo + "/archive/refs/tags/" + release.tag_name + ".zip")
                        GHDownload(store:store,url:archive,name:NSLocalizedString("Source · ", comment: "") + release.tag_name + ".zip",bytes:0)
                    } header: {
                        Text((release.name ?? release.tag_name) + (release.prerelease ? NSLocalizedString(" · Pre-release", comment: "") : ""))
                    }
                }
                if page > 1 { Button(NSLocalizedString("Previous page", comment: "")) { page -= 1 } }
                if releases.count == 10 { Button(NSLocalizedString("Next page", comment: "")) { page += 1 } }
                if tag != nil { NavigationLink(NSLocalizedString("All releases", comment: ""), value: GitHubRoute.releases(repo,nil)) }
            }
        }.id(page).navigationTitle("Releases")
    }
}

private struct GHRepoActions: View {
    @EnvironmentObject private var account: GHAccount
    let repo: GHRepo
    @State private var starred: Bool?
    @State private var delta = 0
    @State private var fork: String?
    @State private var confirm = false
    @State private var pending = false
    @State private var error: String?

    var body: some View {
        GHRepoLabel(repo:repo, starDelta:delta)
        if let login = account.user?.login {
            HStack {
                if let starred {
                    Button {
                        Task { await run(starred ? .unstar : .star) }
                    } label: {
                        Label(starred ? "Unstar" : "Star", systemImage:starred ? "star.fill" : "star")
                    }
                } else if error != nil {
                    Button(NSLocalizedString("Retry", comment:"")) { Task { await run(.status) } }
                }
                Spacer()
                if pending { ProgressView() }
                if !repo.private && !repo.full_name.lowercased().hasPrefix(login.lowercased() + "/") && fork == nil {
                    Button { confirm = true } label: { Label("Fork",systemImage:"arrow.triangle.branch") }
                        .confirmationDialog("Fork \(repo.full_name) → @\(login)?",isPresented:$confirm,titleVisibility:.visible) {
                            Button("Fork") { Task { await run(.fork) } }
                        }
                }
            }
            .buttonStyle(.borderless)
            .disabled(pending)
            .task(id:repo.id) { await run(.status) }
            if let fork {
                NavigationLink(value:GitHubRoute.repository(fork)) { Label(fork,systemImage:"arrow.triangle.branch") }
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
        }
    }

    private func run(_ action: GHAPI.RepoAction) async {
        guard !pending else { return }
        pending = true
        error = nil
        defer { pending = false }
        do {
            let result = try await account.api.perform(action,repo:repo.full_name)
            if action == .fork { fork = result }
            else {
                if action == .star { delta += 1 }
                if action == .unstar { delta -= 1 }
                starred = result != nil
            }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
