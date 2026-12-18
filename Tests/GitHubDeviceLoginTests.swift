import Foundation

final class MockLogin: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    private static let lock = NSLock()
    nonisolated(unsafe) private static var interrupted = false
    override func startLoading() {
        let url = request.url!
        precondition(url.host == "github.com" && request.httpMethod == "POST")
        let body: String
        if url.path == "/login/device/code" {
            if request.value(forHTTPHeaderField:"Mock-Response") == "timeout" {
                client?.urlProtocol(self,didFailWithError:URLError(.timedOut))
                return
            }
            body = #"{"device_code":"test","user_code":"TEST-CODE","interval":1,"expires_in":30}"#
        } else {
            precondition(url.path == "/login/oauth/access_token")
            let reply = request.value(forHTTPHeaderField:"Mock-Response")!
            if reply == "recover" {
                let fail = Self.lock.withLock {
                    defer { Self.interrupted = true }
                    return !Self.interrupted
                }
                if fail {
                    client?.urlProtocol(self,didFailWithError:URLError(.networkConnectionLost))
                    return
                }
                body = #"{"access_token":"mock"}"#
            } else { body = reply }
        }
        client?.urlProtocol(self, didReceive:HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:nil)!, cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self, didLoad:Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main struct TestDeviceLogin {
    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockLogin.self]
        config.httpAdditionalHeaders = ["Mock-Response":"recover"]
        let flow = GitHubDeviceLogin(clientID:"test",session:URLSession(configuration:config))
        let offline = URLSessionConfiguration.ephemeral
        offline.protocolClasses = [MockLogin.self]
        offline.httpAdditionalHeaders = ["Mock-Response":"timeout"]
        let slow = GitHubDeviceLogin(clientID:"test",session:URLSession(configuration:offline))
        var retries = 0
        let fallback = try await slow.begin(fallback:flow.session) { retries += 1 }
        precondition(retries == 1 && fallback.user_code == "TEST-CODE")
        print("Device code fallback passed")
        let challenge = try await flow.begin()
        var states: [Bool] = []
        let recovered = try await flow.token(for:challenge) { states.append($0) }
        precondition(recovered == "mock" && states == [false,true])
        print("Reconnect passed")
        for result in ["success","access_denied","expired_token","authorization_pending"] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockLogin.self]
            config.httpAdditionalHeaders = ["Mock-Response":result == "success" ? #"{"access_token":"mock"}"# : "{\"error\":\"\(result)\"}"]
            let flow = GitHubDeviceLogin(clientID:"test",session:URLSession(configuration:config))
            let code = try await flow.begin()
            precondition(code.user_code == "TEST-CODE")
            let task = Task { try await flow.token(for:code) }
            if result == "authorization_pending" {
                try await Task.sleep(for:.milliseconds(1250))
                task.cancel()
            }
            do {
                let token = try await task.value
                precondition(result == "success" && token == "mock")
            } catch GitHubDeviceLogin.Failure.denied { precondition(result == "access_denied") }
            catch GitHubDeviceLogin.Failure.expired { precondition(result == "expired_token") }
            catch is CancellationError { precondition(result == "authorization_pending") }
            print(result,"passed")
        }
    }
}
