import Foundation
import Network

// All mutable connection state belongs to this private serial queue.
final class GitHubLoginRoutes: @unchecked Sendable {
    static let domains = ["github.com", "github.githubassets.com", "avatars.githubusercontent.com", "api.github.com"]
    static func matches(_ host: String) -> Bool { domains.contains(host) }

    private static func tcp() -> NWParameters {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        options.enableKeepalive = true
        options.connectionTimeout = 6
        return NWParameters(tls:nil,tcp:options)
    }

    private let queue = DispatchQueue(label:"SwiftDL.LoginRoutes")
    private let listener: NWListener
    private var streams: [UUID: Pipe] = [:]
    let password = UUID().uuidString
    private let resolvers: [NWParameters.PrivacyContext]
    init() throws {
        let parameters = Self.tcp()
        parameters.requiredLocalEndpoint = .hostPort(host:.ipv4(.loopback),port:.any)
        listener = try NWListener(using:parameters)
        resolvers = ["https://dns.alidns.com/dns-query","https://doh.pub/dns-query"].map { url in
            let context = NWParameters.PrivacyContext(description:"SwiftDL.Login")
            context.disableLogging()
            context.requireEncryptedNameResolution(true, fallbackResolver:.https(URL(string:url)!, serverAddresses:[]))
            return context
        }
    }

    func configuration() async -> ProxyConfiguration? {
        let number: UInt16? = await withCheckedContinuation { continuation in
            start { continuation.resume(returning:$0) }
        }
        guard let number, let port = NWEndpoint.Port(rawValue:number) else { return nil }
        var proxy = ProxyConfiguration(httpCONNECTProxy:.hostPort(host:"127.0.0.1",port:port))
        proxy.matchDomains = Self.domains
        proxy.applyCredential(username:"SwiftDL", password:password)
        proxy.allowFailover = true
        return proxy
    }

    // Completion and timeout are serialized on queue to resume the waiter only once.
    private var startup: (@Sendable (UInt16?) -> Void)?
    private func finishStartup(_ port: UInt16?) {
        guard let complete = startup else { return }
        startup = nil
        listener.stateUpdateHandler = nil
        if port == nil { listener.cancel() }
        complete(port)
    }

    private func start(_ ready: @escaping @Sendable (UInt16?) -> Void) {
        startup = ready
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.finishStartup(self.listener.port?.rawValue)
            case .failed, .waiting, .cancelled: self.finishStartup(nil)
            default: break
            }
        }
        queue.asyncAfter(deadline:.now()+2) { [weak self] in self?.finishStartup(nil) }
        listener.newConnectionHandler = { [weak self] client in
            guard let self, self.streams.count < 64 else { client.cancel(); return }
            guard case let .hostPort(.ipv4(address), _) = client.endpoint,
                  address.rawValue == IPv4Address.loopback.rawValue else { client.cancel(); return }
            let id = UUID()
            let pipe = Pipe(client, queue:self.queue, password:self.password, resolvers:self.resolvers) { [weak self] in
                self?.streams[id] = nil
            }
            self.streams[id] = pipe
            pipe.start()
        }
        listener.start(queue:queue)
    }

    func stop() {
        queue.async {
            self.listener.cancel()
            for stream in Array(self.streams.values) { stream.close() }
        }
    }

    private final class Pipe: @unchecked Sendable {
        let client: NWConnection
        let queue: DispatchQueue
        let auth: String
        let resolvers: [NWParameters.PrivacyContext]
        let remove: @Sendable () -> Void
        var candidates: [NWConnection] = []
        var upstream: NWConnection?
        var header = Data()
        var closed = false

        init(_ client: NWConnection, queue: DispatchQueue, password: String,
             resolvers: [NWParameters.PrivacyContext], remove: @escaping @Sendable () -> Void) {
            self.client = client
            self.queue = queue
            self.resolvers = resolvers
            self.remove = remove
            auth = "Basic " + Data("SwiftDL:\(password)".utf8).base64EncodedString()
        }

        func close() {
            guard !closed else { return }
            closed = true
            client.cancel()
            candidates.forEach { $0.cancel() }
            remove()
        }

        func start() {
            client.start(queue:queue)
            queue.asyncAfter(deadline:.now()+9) { [weak self] in
                if self?.upstream == nil { self?.close() }
            }
            readHeader()
        }

        func readHeader() {
            client.receive(minimumIncompleteLength:1,maximumLength:8192) { [weak self] bytes,_,ended,error in
                guard let self, !self.closed else { return }
                guard let bytes, error == nil, !ended else { self.close(); return }
                self.header.append(bytes)
                guard self.header.count <= 16384 else { self.close(); return }
                guard let end = self.header.range(of:Data("\r\n\r\n".utf8)) else { self.readHeader(); return }
                let lines = String(decoding:self.header[..<end.lowerBound],as:UTF8.self).components(separatedBy:"\r\n")
                let parts = lines[0].split(separator:" ")
                guard parts.count == 3, parts[0] == "CONNECT", parts[1].hasSuffix(":443"),
                      GitHubLoginRoutes.matches(String(parts[1].dropLast(4)).lowercased()) else {
                    self.reject("403 Forbidden"); return
                }
                guard lines.dropFirst().contains(where: { line in
                    let pair = line.split(separator:":",maxSplits:1)
                    return pair.count == 2 && pair[0].lowercased() == "proxy-authorization" &&
                        pair[1].trimmingCharacters(in:.whitespaces) == self.auth
                }) else {
                    self.reject("407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"SwiftDL\"")
                    return
                }
                self.header.removeSubrange(..<end.upperBound)
                self.race(String(parts[1].dropLast(4)).lowercased())
            }
        }

        func reject(_ code: String) {
            client.send(content:Data("HTTP/1.1 \(code)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8),
                        completion:.contentProcessed { [weak self] _ in self?.close() })
        }

        func race(_ host: String) {
            // TCP only. The original client still authenticates github.com and owns TLS.
            // No fixed address is trusted as an identity, even when DNS fails.
            let fallback = host == "github.com" ? ["20.205.243.166", "20.247.166.64"] : []
            let hosts = Array(repeating:host,count:resolvers.count + 1) + fallback
            for (index, name) in hosts.enumerated() {
                let params = GitHubLoginRoutes.tcp()
                if index > 0 && index <= resolvers.count { params.setPrivacyContext(resolvers[index-1]) }
                let connection = NWConnection(host:NWEndpoint.Host(name), port:443, using:params)
                candidates.append(connection)
                connection.stateUpdateHandler = { [weak self, weak connection] state in
                    guard let self, let connection, !self.closed else { return }
                    switch state {
                    case .ready where self.upstream == nil:
                        self.upstream = connection
                        for other in self.candidates where other !== connection { other.cancel() }
                        self.client.send(content:Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8),
                            completion:.contentProcessed { [weak self] error in
                                guard let self, !self.closed else { return }
                                if error != nil { self.close(); return }
                                if !self.header.isEmpty {
                                    connection.send(content:self.header,completion:.idempotent)
                                    self.header.removeAll()
                                }
                                self.pump(self.client,connection)
                                self.pump(connection,self.client)
                            })
                    case .failed:
                        self.candidates.removeAll { $0 === connection }
                        if self.upstream === connection || self.candidates.isEmpty { self.close() }
                    default: break
                    }
                }
                if index > 0 {
                    // Let a warm system DNS cache win without launching redundant upstream traffic.
                    queue.asyncAfter(deadline:.now()+0.075 * Double(index)) { [weak self] in
                        guard let self, !self.closed, self.upstream == nil else { return }
                        connection.start(queue:self.queue)
                    }
                } else { connection.start(queue:queue) }
            }
        }

        func pump(_ source: NWConnection, _ target: NWConnection) {
            source.receive(minimumIncompleteLength:1,maximumLength:65536) { [weak self] bytes,_,end,error in
                guard let self, !self.closed else { return }
                guard let bytes, error == nil else { self.close(); return }
                target.send(content:bytes,completion:.contentProcessed { [weak self] failure in
                    guard let self, !self.closed else { return }
                    if failure != nil || end { self.close() }
                    else { self.pump(source,target) }
                })
            }
        }
    }
}
