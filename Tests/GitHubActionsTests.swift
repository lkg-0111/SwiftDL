import Foundation

final class MockActions: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        precondition(url.host == "api.github.com")
        precondition(request.value(forHTTPHeaderField:"Authorization") == "Bearer mock")
        let method = request.httpMethod!
        let fork = method == "POST"
        precondition(url.path == (fork ? "/repos/test/repo/forks" : "/user/starred/test/repo"))
        let status = Int(request.value(forHTTPHeaderField:"Mock-Status")!)!
        precondition(method == request.value(forHTTPHeaderField:"Mock-Method"))
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:url,statusCode:status,httpVersion:nil,headerFields:nil)!,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:Data(#"{"full_name":"me/repo"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main struct TestActions {
    static func main() async throws {
        let api = GHAPI(token:"mock")
        let cases: [(GHAPI.RepoAction,String,Int,String?)] = [
            (.status,"GET",404,nil),(.status,"GET",204,"test/repo"),
            (.star,"PUT",204,"test/repo"),(.unstar,"DELETE",204,nil),
            (.fork,"POST",202,"me/repo"),(.fork,"POST",403,nil)
        ]
        for (action,method,status,expected) in cases {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockActions.self]
            config.httpAdditionalHeaders = ["Mock-Status":String(status),"Mock-Method":method]
            do {
                let result = try await api.perform(action,repo:"test/repo",session:URLSession(configuration:config))
                precondition(status != 403 && result == expected)
            } catch { precondition(status == 403) }
        }
        print("Repository actions passed")
    }
}
