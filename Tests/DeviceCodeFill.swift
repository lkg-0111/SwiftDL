// Run from the project root with swiftc -parse-as-library Tests/DeviceCodeFill.swift -o /tmp/testFill
import WebKit

@main struct DeviceCodeFillTests {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let source = try String(contentsOfFile:"Sources/SwiftDL/GitHubAccount.swift",encoding:.utf8)
        let script = source.components(separatedBy:"static let script = #\"\"\"")[1].components(separatedBy:"\"\"\"#")[0]
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame:.init(x:0,y:0,width:400,height:700),configuration:config)
        let html = "<form>" + String(repeating:"<input maxlength='1'>", count:8) + "</form><script>window.edits=0;document.addEventListener('input',()=>window.edits++);</script>"
        web.loadHTMLString(html,baseURL:URL(string:"https://fixture.invalid/login/device"))
        while web.isLoading { try await Task.sleep(for:.milliseconds(50)) }
        let origin = try await web.evaluateJavaScript("location.origin") as! String
        let test = script.replacingOccurrences(of:"https://github.com",with:origin)
        func fill(_ js: String) async throws -> Bool {
            try await web.callAsyncJavaScript(js,arguments:["code":"ABCD-EFGH"],in:nil,contentWorld:.defaultClient) as! Bool
        }
        let rejected = try await fill(script)
        precondition(!rejected)
        let success = try await fill(test)
        let output = try await web.evaluateJavaScript("Array.from(document.querySelectorAll('input'),x=>x.value).join('') + ':' + window.edits") as! String
        print(success,output)
        guard success && output == "ABCDEFGH:8" else { exit(1) }
        _ = try await web.evaluateJavaScript("document.querySelector('input').type='password'")
        let password = try await fill(test)
        precondition(!password)
        print("Wrong origin and password form rejected")
    }
}
