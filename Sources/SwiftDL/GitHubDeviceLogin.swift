import Foundation

struct GitHubDeviceLogin: Sendable {
    let clientID: String
    var session: URLSession = GHAPI.session

    struct Challenge: Decodable, Sendable {
        let device_code, user_code: String
        let interval, expires_in: Int
    }
    struct Reply: Decodable, Sendable {
        let access_token, error: String?
        let interval, expires_in, refresh_token_expires_in: Int?
        let refresh_token: String?

        func credential() throws -> Credential {
            guard let token = access_token, !token.isEmpty else {
                throw GHFailure(NSLocalizedString("Your token is invalid or expired. Sign in again.",comment:""))
            }
            return Credential(access:token,refresh:refresh_token,
                expires:expires_in.map { Date().addingTimeInterval(Double($0)) },
                refreshExpires:refresh_token_expires_in.map { Date().addingTimeInterval(Double($0)) })
        }
    }

    struct Credential: Codable, Sendable {
        let access: String
        var refresh: String?
        var expires: Date?
        var refreshExpires: Date?

        var needsRenewal: Bool {
            refresh != nil && (expires?.timeIntervalSinceNow ?? .infinity) < 300
        }

        var stored: String {
            get throws { String(decoding:try JSONEncoder().encode(self),as:UTF8.self) }
        }
        static func decode(_ input: String) throws -> Self {
            if input.hasPrefix("{") { return try JSONDecoder().decode(Self.self,from:Data(input.utf8)) }
            return Self(access:input)
        }
    }

    func renew(_ old: Credential) async throws -> Credential {
        guard let refresh = old.refresh, (old.refreshExpires?.timeIntervalSinceNow ?? .infinity) > 0 else {
            throw GHFailure(NSLocalizedString("Your token is invalid or expired. Sign in again.",comment:""))
        }
        let data = try await post("oauth/access_token", ["grant_type":"refresh_token","refresh_token":refresh])
        return try JSONDecoder().decode(Reply.self,from:data).credential()
    }
    enum Failure: LocalizedError {
        case configuration, expired, denied
        var errorDescription: String? {
            switch self {
            case .configuration: NSLocalizedString("Check the Client ID and enable Device Flow on GitHub.", comment:"")
            case .expired: NSLocalizedString("Code expired. Sign in again.", comment:"")
            case .denied: NSLocalizedString("Canceled", comment:"")
            }
        }
    }

    static let verificationURL = URL(string:"https://github.com/login/device")!

    static func transient(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet,
                .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
                .resourceUnavailable].contains(urlError.code)
    }

    private func post(_ path: String, _ values: [String:String]) async throws -> Data {
        var request = URLRequest(url: URL(string:"https://github.com/login/" + path)!, cachePolicy:.reloadIgnoringLocalCacheData, timeoutInterval:path == "device/code" ? 8 : 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField:"Accept")
        request.setValue("application/json", forHTTPHeaderField:"Content-Type")
        var body = values
        body["client_id"] = clientID
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for:request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 429 || http.statusCode == 403 {
            throw GHFailure(NSLocalizedString("GitHub limited access or request frequency. Try again later.",comment:""))
        }
        if (500...599).contains(http.statusCode) { throw URLError(.resourceUnavailable) }
        if [400,404,422].contains(http.statusCode) { throw Failure.configuration }
        guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    func begin(writePublic: Bool = false, fallback: URLSession? = nil,
               retrying: @MainActor @Sendable () -> Void = {}) async throws -> Challenge {
        let scope = ["scope":writePublic ? "public_repo" : ""]
        let data: Data
        do { data = try await post("device/code", scope) }
        catch where Self.transient(error) || (error as? URLError)?.code == .badServerResponse {
            try Task.checkCancellation()
            await retrying()
            if fallback == nil { try await Task.sleep(for:.seconds(2)) }
            let alternate = Self(clientID:clientID, session:fallback ?? session)
            data = try await alternate.post("device/code", scope)
        }
        guard let code = try? JSONDecoder().decode(Challenge.self, from:data),
              !code.device_code.isEmpty, !code.user_code.isEmpty,
              (1...3600).contains(code.expires_in), (1...3600).contains(code.interval)
        else {
            let reply = try? JSONDecoder().decode(Reply.self,from:data)
            switch reply?.error {
            case "device_flow_disabled", "incorrect_client_credentials": throw Failure.configuration
            case "slow_down", "rate_limit_exceeded":
                throw GHFailure(NSLocalizedString("GitHub limited access or request frequency. Try again later.",comment:""))
            default: throw GHFailure(NSLocalizedString("GitHub is unavailable. Try again later.",comment:""))
            }
        }
        return code
    }

    func authorize(for code: Challenge, connection: @MainActor @Sendable (Bool) -> Void = { _ in }) async throws -> Credential {
        let deadline = ContinuousClock.now.advanced(by:.seconds(code.expires_in))
        var delay = code.interval
        var backoff = 0
        while ContinuousClock.now < deadline {
            try await Task.sleep(until:min(deadline, ContinuousClock.now.advanced(by:.seconds(max(delay, backoff)))), clock:.continuous)
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { break }
            let data: Data
            do {
                data = try await post("oauth/access_token", [
                    "device_code":code.device_code,
                    "grant_type":"urn:ietf:params:oauth:grant-type:device_code"
                ])
                try Task.checkCancellation()
                if backoff > 0 { await connection(true) }
                backoff = 0
            } catch where Self.transient(error) {
                try Task.checkCancellation()
                backoff = min(30, max(delay, backoff) * 2)
                await connection(false)
                continue
            }
            let reply = try JSONDecoder().decode(Reply.self, from:data)
            if reply.access_token != nil { return try reply.credential() }
            switch reply.error {
            case "authorization_pending": continue
            case "slow_down": delay = max(delay + 5, min(reply.interval ?? 0, 3600))
            case "expired_token": throw Failure.expired
            case "access_denied": throw Failure.denied
            default: throw Failure.configuration
            }
        }
        throw Failure.expired
    }
}
