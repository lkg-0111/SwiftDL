import ActivityKit

struct DownloadActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var progress: Double
        var speed: String
        var status: String
    }

    var downloadID: String
    var fileName: String
}
