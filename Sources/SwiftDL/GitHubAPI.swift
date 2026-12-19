import Foundation

enum GitHubRoute: Hashable {
    case author(String)
    case library(Bool)
    case repository(String)
    case branches(String)
    case folder(String, String, String)
    case file(String, String, String)
    case releases(String, String?)

    static func parse(_ input: String) -> GitHubRoute? {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("git@github.com:") { value = String(value.dropFirst(15)) }
        if value.hasPrefix("@") || value.hasPrefix("/") { value.removeFirst() }
        else if !value.contains("://") && !value.contains("/") { return nil }
        if !value.contains("://") {
            if !["github.com/", "www.github.com/", "raw.githubusercontent.com/"].contains(where: value.lowercased().hasPrefix) {
                guard !value.isEmpty else { return nil }
                value = "github.com/" + value
            }
            value = "https://" + value
        }
        guard let url = URL(string: value), let host = url.host?.lowercased(),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              ["github.com", "www.github.com", "raw.githubusercontent.com"].contains(host),
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        var parts = Array(url.pathComponents.dropFirst())
        if parts.count == 1, host != "raw.githubusercontent.com",
           parts[0].range(of: #"^[a-zA-Z0-9-]+$"#, options: .regularExpression) != nil {
            return .author(parts[0])
        }
        guard parts.count >= 2 else { return nil }
        if parts[1].hasSuffix(".git") { parts[1].removeLast(4) }
        guard parts[0].range(of: #"^[a-zA-Z0-9-]+$"#, options: .regularExpression) != nil,
              parts[1].range(of: #"^[a-zA-Z0-9_.-]+$"#, options: .regularExpression) != nil,
              !parts.contains(".."), !parts.contains(".") else { return nil }
        let repo = parts[0] + "/" + parts[1]
        if host == "raw.githubusercontent.com" { parts.insert("blob", at: 2) }
        if parts.count == 3 && parts[2] == "branches" { return .branches(repo) }
        guard parts.count > 2 else { return .repository(repo) }
        if parts[2] == "releases" {
            if parts.count > 4 && ["tag","download"].contains(parts[3]) {
                return .releases(repo, parts[3] == "tag" ? parts.dropFirst(4).joined(separator: "/") : parts[4])
            }
            return .releases(repo, nil)
        }
        if parts.count >= 4 && ["tree","blob","raw"].contains(parts[2]) {
            if parts.count > 5 && parts[3] == "refs" && parts[4] == "heads" { parts.removeSubrange(3...4) }
            let path = parts.dropFirst(4).joined(separator: "/")
            return parts[2] == "tree" || path.isEmpty ? .folder(repo,parts[3],path) : .file(repo,parts[3],path)
        }
        return .repository(repo)
    }
}

struct GHRepo: Decodable, Identifiable, Sendable {
    let id: Int
    let full_name: String
    let `private`: Bool
    let visibility: String?
    let description: String?
    let stargazers_count: Int
    let language: String?
    let default_branch: String
}
struct GHBranch: Decodable, Sendable { let name: String }
struct GHAuthor: Decodable, Identifiable, Sendable {
    let id: Int
    let login, type: String
}
struct GHAuthors: Decodable, Sendable { let items: [GHAuthor] }
struct GHSearch: Decodable, Sendable { let items: [GHRepo]; let total_count: Int }
struct GHEntry: Decodable, Identifiable, Sendable {
    var id: String { path }
    let name, path, type: String
    let size: Int64
}
struct GHAsset: Decodable, Identifiable, Sendable {
    let id: Int
    let name: String
    let size: Int64
    let browser_download_url: URL
}
struct GHRelease: Decodable, Identifiable, Sendable {
    let id: Int
    let tag_name: String
    let name: String?
    let prerelease: Bool
    let assets: [GHAsset]
}
struct GHFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

final class GHNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct GHAPI: Sendable {
    private let resolve: @Sendable () async throws -> String?
    init(token: String? = nil) { resolve = { token } }
    init(resolve: @escaping @Sendable () async throws -> String?) { self.resolve = resolve }
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration:config, delegate:GHNoRedirect(), delegateQueue:nil)
    }()
    func get<T: Decodable & Sendable>(_ path: String, _ query: [String:String] = [:]) async throws -> T {
        var components = URLComponents(string: "https://api.github.com")!
        components.path = "/" + path
        components.queryItems = query.isEmpty ? nil : query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw GHFailure(NSLocalizedString("Invalid address", comment: "")) }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("SwiftDL-iOS", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let token = try await resolve() {
            request.setValue("Bearer " + token, forHTTPHeaderField:"Authorization")
        }
        let (data, response) = try await Self.session.data(for: request)
        try Task.checkCancellation()
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return try JSONDecoder().decode(T.self, from: data)
        case 401: throw GHFailure(NSLocalizedString("Your token is invalid or expired. Sign in again.", comment: ""))
        case 403, 429: throw GHFailure(NSLocalizedString("GitHub limited access or request frequency. Try again later.", comment: ""))
        case 404: throw GHFailure(NSLocalizedString("Check the repository path and token permissions.", comment: ""))
        case 422: throw GHFailure(NSLocalizedString("Try another search or check the repository path.", comment: ""))
        default: throw GHFailure(NSLocalizedString("GitHub is unavailable. Try again later.", comment: ""))
        }
    }

    func authors(_ query: String) async throws -> [GHAuthor] {
        let matches: GHAuthors = try await get("search/users", ["q":query + " in:login", "per_page":"5"])
        return matches.items.sorted {
            $0.login.lowercased() == query.lowercased() && $1.login.lowercased() != query.lowercased()
        }
    }

    func source(_ repo: String, _ ref: String, _ path: String) async throws -> String {
        struct Contents: Decodable { let content: String?; let size: Int }
        let file: Contents = try await get("repos/\(repo)/contents/\(path)", ["ref":ref])
        guard file.size <= 1_048_576, let text = file.content,
              let data = Data(base64Encoded: text, options: .ignoreUnknownCharacters),
              !data.contains(0), let source = String(data: data, encoding: .utf8) else {
            throw GHFailure(NSLocalizedString("Preview supports UTF-8 text up to 1 MB. Download the original at the top right.", comment: ""))
        }
        return source
    }
}

extension GHAPI {
    enum RepoAction { case status, star, unstar, fork }

    func perform(_ action: RepoAction, repo: String, session: URLSession = GHAPI.session) async throws -> String? {
        guard let token = try await resolve(), repo.range(of:#"^[\w-]+/[\w.-]+$"#, options:.regularExpression) != nil,
              ![".", ".."].contains(String(repo.split(separator:"/").last ?? "")) else {
            throw GHFailure(NSLocalizedString("Check the repository path and token permissions.", comment:""))
        }
        let path = action == .fork ? "repos/\(repo)/forks" : "user/starred/\(repo)"
        var request = URLRequest(url:URL(string:"https://api.github.com/" + path)!,timeoutInterval:25)
        request.httpMethod = switch action {
        case .status: "GET"
        case .star: "PUT"
        case .unstar: "DELETE"
        case .fork: "POST"
        }
        request.setValue("Bearer " + token, forHTTPHeaderField:"Authorization")
        request.setValue("SwiftDL-iOS", forHTTPHeaderField:"User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField:"Accept")
        if action == .star { request.setValue("0", forHTTPHeaderField:"Content-Length") }
        if action == .fork {
            request.setValue("application/json", forHTTPHeaderField:"Content-Type")
            request.httpBody = Data("{}".utf8)
        }
        let (data,response) = try await session.data(for:request)
        try Task.checkCancellation()
        let status = (response as? HTTPURLResponse)?.statusCode
        switch (action,status) {
        case (.status,404), (.unstar,204): return nil
        case (.status,204), (.star,204): return repo
        case (.fork,202), (.fork,200):
            struct Fork: Decodable { let full_name: String }
            return try JSONDecoder().decode(Fork.self,from:data).full_name
        case (_,401): throw GHFailure(NSLocalizedString("Your token is invalid or expired. Sign in again.",comment:""))
        default:
            struct APIError: Decodable { let message: String }
            throw GHFailure((try? JSONDecoder().decode(APIError.self,from:data))?.message ??
                NSLocalizedString("Check the repository path and token permissions.", comment:""))
        }
    }
}

struct SwiftDLRelease: Decodable, Sendable {
    let tag_name: String
    let prerelease: Bool
    let draft: Bool

    static func parts(_ tag: String) -> [Int]? {
        let text = tag.first == "v" || tag.first == "V" ? String(tag.dropFirst()) : tag
        let fields = text.split(separator:".",omittingEmptySubsequences:false)
        guard (1...3).contains(fields.count) else { return nil }
        var result = [Int]()
        for field in fields {
            guard !field.isEmpty, field.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(field) else { return nil }
            result.append(value)
        }
        return result + Array(repeating:0,count:3-result.count)
    }

    static func latest(_ releases: [Self]) -> String? {
        releases.filter { !$0.draft && !$0.prerelease && parts($0.tag_name) != nil }
            .max { (parts($0.tag_name) ?? []).lexicographicallyPrecedes(parts($1.tag_name) ?? []) }?.tag_name
    }

    static func newer(_ tag: String, than current: String) -> Bool {
        guard let a = parts(tag), let b = parts(current) else { return false }
        return b.lexicographicallyPrecedes(a)
    }
}
