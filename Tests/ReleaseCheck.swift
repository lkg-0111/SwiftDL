import Foundation
@main struct CheckRelease {
    static func main() {
        typealias Release = SwiftDLRelease
        precondition(Release.latest([]) == nil)
        precondition(Release.newer("v1.10",than:"1.9.9"))
        precondition(!Release.newer("v1.0.0",than:"1.0"))
        precondition(!Release.newer("V0.9",than:"1.0"))
        precondition(Release.latest(["v1.0","v1.2.1","2.0-beta","v3..1","1.1","9.1","8.0"].map {
            Release(tag_name:$0,prerelease:$0=="9.1",draft:$0=="8.0")
        }) == "v1.2.1")
        print("Release checks passed")
    }
}
