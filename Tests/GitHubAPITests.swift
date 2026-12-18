import Foundation

@main struct GitHubAPITests {
    static func main() async throws {
        let repo = "octocat/Hello-World"
        for name in [repo, "github.com/" + repo, "https://github.com/" + repo + ".git", "git@github.com:" + repo + ".git"] {
            precondition(GitHubRoute.parse(name) == .repository(repo), name)
        }
        precondition(GitHubRoute.parse("github.com/" + repo + "/blob/master/README#L1") == .file(repo,"master","README"))
        precondition(GitHubRoute.parse("github.com/" + repo + "/tree/master/src") == .folder(repo,"master","src"))
        precondition(GitHubRoute.parse("github.com/" + repo + "/releases/tag/v1") == .releases(repo,"v1"))
        precondition(GitHubRoute.parse("swift ui") == nil)
        precondition(GitHubRoute.parse("https://example.org/x/y") == nil)
        for prefix in ["", "/", "github.com/", "https://github.com/"] {
            precondition(GitHubRoute.parse(prefix + repo + "/releases/tag/v1") == .releases(repo,"v1"))
            precondition(GitHubRoute.parse(prefix + repo + "/blob/master/README") == .file(repo,"master","README"))
        }
        for login in ["@octocat","github.com/octocat","https://github.com/octocat/","octocat/"] {
            precondition(GitHubRoute.parse(login) == .author("octocat"), login)
        }
        precondition(GitHubRoute.parse("octocat") == nil)
        print("Routes passed")
        if !CommandLine.arguments.contains("--live") { return }
        let authors = try await GHAPI().authors("octocat")
        let repos: [GHRepo] = try await GHAPI().get("users/octocat/repos",["sort":"updated","per_page":"30","page":"1"])
        precondition(authors.first?.login == "octocat" && !repos.isEmpty)
        print("Author matched",authors.count,repos.count)
        let project: GHRepo = try await GHAPI().get("repos/" + repo)
        let entries: [GHEntry] = try await GHAPI().get("repos/" + repo + "/contents",["ref":project.default_branch])
        let source = try await GHAPI().source(repo,project.default_branch,"README")
        let releases: [GHRelease] = try await GHAPI().get("repos/aria2/aria2/releases",["per_page":"1"])
        let search: GHSearch = try await GHAPI().get("search/repositories",["q":"aria2","per_page":"2"])
        precondition(!entries.isEmpty && !source.isEmpty && !search.items.isEmpty && releases.first?.assets.isEmpty == false)
        print(project.full_name, entries.count, source.count, releases[0].assets.count, search.items.count)
    }
}
