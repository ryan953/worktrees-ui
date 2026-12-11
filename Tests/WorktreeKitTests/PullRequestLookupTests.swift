import Foundation
import Testing

@testable import WorktreeKit

/// Pull request lookup, against a stand-in for `gh`.
///
/// The stand-in behaves like a busy repository: every branch it is asked about by name
/// has a merged pull request, every commit it is asked about is the head of one (and is
/// contained in another that is not), and a listing of the newest pull requests holds
/// none of them. A lookup that lists rather than asks finds nothing, which is how every
/// worktree in a large repository came to look like it had no pull request.
@Suite("Pull request lookup")
struct PullRequestLookupTests {
    static let fakeGh = #"""
        #!/bin/sh
        echo call >> "$FAKE_GH_LOG"
        if [ "$1 $2" != "api graphql" ]; then
          echo '[]'
          exit 0
        fi
        printf '{"data":{"repository":{'
        sep=''
        n=100
        for arg in "$@"; do
          case "$arg" in
            b[0-9]*=*)
              key=${arg%%=*}
              branch=${arg#*=}
              n=$((n + 1))
              printf '%s"%s":{"nodes":[{"number":%d,"title":"Work on %s","url":"https://github.com/acme/widgets/pull/%d","state":"MERGED","isDraft":false,"headRefName":"%s","headRefOid":"0000","baseRefName":"main"}]}' \
                "$sep" "$key" "$n" "$branch" "$n" "$branch"
              sep=','
              ;;
            c[0-9]*=*)
              key=${arg%%=*}
              sha=${arg#*=}
              n=$((n + 1))
              printf '%s"%s":{"associatedPullRequests":{"nodes":[{"number":%d,"title":"Head","url":"u","state":"MERGED","isDraft":false,"headRefName":"pushed-%s","headRefOid":"%s","baseRefName":"main"},{"number":1,"title":"Merged it","url":"u","state":"OPEN","isDraft":false,"headRefName":"other","headRefOid":"ffff","baseRefName":"main"}]}}' \
                "$sep" "$key" "$n" "$sha" "$sha"
              sep=','
              ;;
          esac
        done
        printf '}}}\n'
        """#

    struct FakeGitHub {
        var client: GitHubClient
        var log: String

        var callCount: Int {
            let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").count
        }
    }

    static func makeFakeGitHub(in directory: String) throws -> FakeGitHub {
        let script = (directory as NSString).appendingPathComponent("gh")
        try fakeGh.write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        let log = (directory as NSString).appendingPathComponent("gh.log")
        var environment = ShellEnvironment.environment(path: ShellEnvironment.merge(""))
        environment["FAKE_GH_LOG"] = log
        return FakeGitHub(client: GitHubClient(executable: script, environment: environment), log: log)
    }

    static func temporaryDirectory() throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("worktrees-ui-gh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @Test("A worktree's pull request is found however many newer ones the repository has")
    func scannerFindsPullRequestByBranch() async throws {
        let fixture = try await ScannerIntegrationTests.makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let path = try await fixture.addWorktree("merged", branch: "feature/merged")
        try await fixture.commit("merged work", in: path)
        let detached = (fixture.workingCopy as NSString).appendingPathComponent(".claude/worktrees/detached")
        try await fixture.run(["worktree", "add", "--detach", detached])
        try await fixture.commit("detached work", in: detached)
        let detachedHead = try await fixture.run(["rev-parse", "HEAD"], in: detached)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try await fixture.run(["remote", "set-url", "origin", "https://github.com/acme/widgets.git"])

        let fake = try Self.makeFakeGitHub(in: fixture.root)
        let scanner = WorktreeScanner(git: fixture.git, github: fake.client)
        let repositories = await scanner.scan(
            options: ScanOptions(
                roots: [fixture.root], maxDepth: 1, commitLimit: 20, lookUpPullRequests: true)
        )
        let repository = try #require(repositories.first)
        #expect(repository.warning == nil)

        let worktree = try #require(repository.worktrees.first { $0.branch == "feature/merged" })
        #expect(worktree.pullRequest?.state == .merged)
        #expect(worktree.pullRequest?.headRefName == "feature/merged")

        // No branch to ask by, so the match is on the head commit — and only on the
        // pull request whose head it is, not the one that merely contains it.
        let detachedWorktree = try #require(repository.worktrees.first { $0.path == detached })
        #expect(detachedWorktree.branch == nil)
        #expect(detachedWorktree.pullRequest?.headRefName == "pushed-\(detachedHead)")

        // The working copy sits on the default branch; it is not asked about, so a
        // fork's pull request from its own `main` cannot be pinned on it.
        let main = try #require(repository.mainWorktree)
        #expect(main.pullRequest == nil)
    }

    @Test("Many branches are batched into a few requests, and none is dropped")
    func batchesBranches() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = try Self.makeFakeGitHub(in: directory)

        let branches = (0..<120).map { "user/branch-\($0)" }
        let found = try await fake.client.pullRequests(
            slug: "acme/widgets", branches: branches + ["user/branch-0"], in: directory)

        #expect(Set(found.byBranch.keys) == Set(branches))
        #expect(found.byBranch.allSatisfy { $0.key == $0.value.headRefName })
        // 120 distinct branches, 50 to a request.
        #expect(fake.callCount == 3)
    }

    @Test("A branch with several pull requests is shown with the most alive, then the newest")
    func prefersLivePullRequest() throws {
        let json = """
            {"data":{"repository":{
              "b0":{"nodes":[
                {"number":7,"title":"Again","url":"u7","state":"CLOSED","isDraft":false,"headRefName":"a","headRefOid":"0","baseRefName":"main"},
                {"number":5,"title":"Reopened","url":"u5","state":"OPEN","isDraft":true,"headRefName":"a","headRefOid":"0","baseRefName":"main"},
                {"number":3,"title":"First","url":"u3","state":"CLOSED","isDraft":false,"headRefName":"a","headRefOid":"0","baseRefName":"main"}
              ]},
              "b1":{"nodes":[
                {"number":9,"title":"Later","url":"u9","state":"MERGED","isDraft":false,"headRefName":"b","headRefOid":"0","baseRefName":"main"},
                {"number":4,"title":"Earlier","url":"u4","state":"MERGED","isDraft":false,"headRefName":"b","headRefOid":"0","baseRefName":"main"}
              ]},
              "b2":{"nodes":[]}
            }}}
            """
        let found = try GitHubClient.parse(Data(json.utf8)).byBranch
        #expect(found["a"]?.number == 5)
        #expect(found["b"]?.number == 9)
        #expect(found.count == 2)
    }

    @Test("Branch names go to gh as string variables, never into the query text")
    func passesBranchesAsVariables() {
        let arguments = GitHubClient.graphQLArguments(
            owner: "acme", name: "widgets", keys: [.branch("123"), .branch(#"we"ird"#), .commit("abc123")])
        #expect(arguments.contains("b0=123"))
        #expect(arguments.contains(#"b1=we"ird"#))
        #expect(arguments.contains("c2=abc123"))
        let query = try? #require(arguments.last { $0.hasPrefix("query=") })
        #expect(query?.contains("we\"ird") == false)
        #expect(!arguments.contains("-F"))
    }
}
