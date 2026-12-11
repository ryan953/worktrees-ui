import Foundation

/// The pull requests found for a repository's worktrees.
public struct PullRequestLookup: Sendable, Equatable {
    /// Keyed by the pull request's head branch.
    public var byBranch: [String: PullRequest]
    /// Keyed by the pull request's head commit.
    public var byHeadCommit: [String: PullRequest]

    public init(byBranch: [String: PullRequest] = [:], byHeadCommit: [String: PullRequest] = [:]) {
        self.byBranch = byBranch
        self.byHeadCommit = byHeadCommit
    }

    /// The pull request for a worktree.
    ///
    /// A worktree on a branch goes by the branch name alone. A detached one has no
    /// name to go by, so it matches only a pull request whose head is exactly the
    /// commit it sits on.
    public func pullRequest(branch: String?, head: String) -> PullRequest? {
        if let branch { return byBranch[branch] }
        return head.isEmpty ? nil : byHeadCommit[head]
    }
}

/// Looks up pull requests through the `gh` CLI.
///
/// `gh` is used rather than the REST API directly because it already holds the token,
/// handles enterprise hosts, and means the app never stores a credential of its own.
public struct GitHubClient: Sendable {
    public var executable: String?
    public var environment: [String: String]

    public var isAvailable: Bool { executable != nil }

    public init(executable: String?, environment: [String: String]) {
        self.executable = executable
        self.environment = environment
    }

    private struct RawPullRequest: Decodable {
        var number: Int
        var title: String
        var url: String
        var state: String
        var isDraft: Bool
        var headRefName: String
        var headRefOid: String
        var baseRefName: String
    }

    private struct RawConnection: Decodable {
        var nodes: [RawPullRequest]
    }

    /// One aliased field: a branch's `pullRequests`, or a commit's
    /// `associatedPullRequests`, which is null when GitHub does not have the commit.
    private struct RawField: Decodable {
        var nodes: [RawPullRequest]?
        var associatedPullRequests: RawConnection?
    }

    private struct RawResponse: Decodable {
        struct Payload: Decodable {
            var repository: [String: RawField?]?
        }
        var data: Payload?
    }

    enum Key: Hashable, Comparable {
        case branch(String)
        case commit(String)
    }

    /// Aliases per GraphQL request. Each alias returns at most `perKey` nodes, so this
    /// keeps one response small while still covering a busy repository's worktrees in
    /// a call or two.
    static let keysPerRequest = 50
    /// A branch name is reused rarely; a few pull requests is enough to find the live one.
    static let perKey = 10
    static let fields = "number title url state isDraft headRefName headRefOid baseRefName"

    /// The pull requests whose head is one of `branches` or one of `commits`.
    ///
    /// The lookup names each branch rather than listing the repository's newest pull
    /// requests: in a busy repository the newest few hundred cover less than a day, so
    /// a worktree whose pull request merged last week would look like it never had one.
    /// Every name and commit is an aliased field of one GraphQL query, so a repository
    /// with dozens of worktrees still costs a single round trip.
    public func pullRequests(
        slug: String,
        branches: [String],
        commits: [String] = [],
        in directory: String
    ) async throws -> PullRequestLookup {
        guard let executable else { return PullRequestLookup() }
        let parts = slug.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return PullRequestLookup() }
        let keys = Set(branches.map(Key.branch) + commits.map(Key.commit)).sorted()

        var lookup = PullRequestLookup()
        for start in stride(from: 0, to: keys.count, by: Self.keysPerRequest) {
            let batch = Array(keys[start..<min(start + Self.keysPerRequest, keys.count)])
            let result = try await ProcessRunner.run(
                executable: executable,
                arguments: Self.graphQLArguments(owner: parts[0], name: parts[1], keys: batch),
                workingDirectory: directory,
                environment: environment,
                timeout: 60
            )
            guard result.succeeded else {
                throw ProcessError.failed(
                    command: "gh api graphql (pull requests for \(slug))",
                    status: result.status,
                    message: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            let found = try Self.parse(Data(result.stdout.utf8))
            lookup.byBranch.merge(found.byBranch) { _, new in new }
            lookup.byHeadCommit.merge(found.byHeadCommit) { _, new in new }
        }
        return lookup
    }

    /// Arguments for `gh` that ask for the pull requests of each key.
    ///
    /// Branch names and commits travel as `-f` variables, never spliced into the query
    /// text: `-f` keeps them strings (where `-F` would turn a branch called `123` into a
    /// number), and a name containing a quote cannot break the query.
    static func graphQLArguments(owner: String, name: String, keys: [Key]) -> [String] {
        var declarations = ["$owner: String!", "$name: String!"]
        var selections: [String] = []
        var arguments = ["api", "graphql", "-f", "owner=\(owner)", "-f", "name=\(name)"]
        for (index, key) in keys.enumerated() {
            switch key {
            case let .branch(branch):
                let alias = "b\(index)"
                declarations.append("$\(alias): String!")
                selections.append(
                    "\(alias): pullRequests(headRefName: $\(alias), first: \(perKey), "
                        + "orderBy: {field: CREATED_AT, direction: DESC}) { nodes { \(fields) } }"
                )
                arguments += ["-f", "\(alias)=\(branch)"]
            case let .commit(sha):
                let alias = "c\(index)"
                declarations.append("$\(alias): GitObjectID!")
                selections.append(
                    "\(alias): object(oid: $\(alias)) { ... on Commit { "
                        + "associatedPullRequests(first: \(perKey)) { nodes { \(fields) } } } }"
                )
                arguments += ["-f", "\(alias)=\(sha)"]
            }
        }
        let query =
            "query(\(declarations.joined(separator: ", "))) { "
            + "repository(owner: $owner, name: $name) { \(selections.joined(separator: " ")) } }"
        arguments += ["-f", "query=\(query)"]
        return arguments
    }

    /// Pick one pull request per branch, and per head commit, from a GraphQL response.
    ///
    /// A branch can carry several pull requests over its life — a closed one and then
    /// a reopened one. Prefer whichever is most alive, then the newest.
    ///
    /// A commit's associated pull requests include any that merely contain it, such
    /// as the one that merged it into the default branch. Each is filed under its own
    /// head commit, so a detached worktree only matches a pull request whose head is
    /// the commit it sits on.
    static func parse(_ data: Data) throws -> PullRequestLookup {
        let response = try JSONDecoder().decode(RawResponse.self, from: data)
        var lookup = PullRequestLookup()
        for case let field? in (response.data?.repository ?? [:]).values {
            for item in field.nodes ?? [] {
                keep(pullRequest(item), as: item.headRefName, in: &lookup.byBranch)
            }
            for item in field.associatedPullRequests?.nodes ?? [] {
                keep(pullRequest(item), as: item.headRefOid, in: &lookup.byHeadCommit)
            }
        }
        return lookup
    }

    private static func pullRequest(_ item: RawPullRequest) -> PullRequest {
        PullRequest(
            number: item.number,
            title: item.title,
            url: item.url,
            state: PullRequest.State(rawValue: item.state.uppercased()) ?? .closed,
            isDraft: item.isDraft,
            headRefName: item.headRefName,
            baseRefName: item.baseRefName
        )
    }

    private static func keep(
        _ pr: PullRequest, as key: String, in table: inout [String: PullRequest]
    ) {
        guard let existing = table[key] else {
            table[key] = pr
            return
        }
        if rank(pr.state) > rank(existing.state)
            || (rank(pr.state) == rank(existing.state) && pr.number > existing.number)
        {
            table[key] = pr
        }
    }

    private static func rank(_ state: PullRequest.State) -> Int {
        switch state {
        case .open: 2
        case .merged: 1
        case .closed: 0
        }
    }
}
