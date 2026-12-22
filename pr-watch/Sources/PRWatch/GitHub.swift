import Foundation

/// One pull request, trimmed down to what the menu shows.
struct PullRequest: Identifiable, Decodable {
    let number: Int
    let title: String
    let url: URL
    let isDraft: Bool
    let reviewDecision: String?
    /// GitHub's merge check: MERGEABLE, CONFLICTING, or UNKNOWN while it's still working it out.
    let mergeable: String
    /// OPEN, CLOSED, or MERGED.
    let state: String
    let updatedAt: Date
    /// The branch this PR merges into, and the PR's own branch. Used to spot stacked PRs.
    let baseRefName: String
    let headRefName: String
    let repository: Repo
    let commits: Commits
    /// The last few comments, reviews, and pushes. Only fetched for PRs you commented on or reviewed.
    let timelineItems: Timeline?

    struct Repo: Decodable { let nameWithOwner: String }
    struct Timeline: Decodable { let nodes: [TimelineEvent] }
    /// One timeline entry. Comments and reviews have an `author`, events have an `actor`,
    /// and pushes have a `commit`. Entry types the query doesn't ask about decode as all nil.
    struct TimelineEvent: Decodable {
        let author: Account?
        let actor: Account?
        let commit: PushedCommit?

        /// Who did it, or nil if it was a bot or GitHub can't tell.
        var humanLogin: String? {
            let account = author ?? actor
            if let account { return account.isBot ? nil : account.login }
            return commit?.author?.user?.login
        }
    }
    struct Account: Decodable {
        let login: String
        let kind: String
        /// Bot commits come back as a User named like "release-bot[bot]", so check the name too.
        var isBot: Bool { kind == "Bot" || login.hasSuffix("[bot]") }
    }
    struct PushedCommit: Decodable { let author: CommitAuthor? }
    struct CommitAuthor: Decodable { let user: CommitUser? }
    struct CommitUser: Decodable { let login: String }

    /// Login of the last person (not bot) who commented, reviewed, pushed, or re-requested review.
    var lastHumanLogin: String? { timelineItems?.nodes.reversed().lazy.compactMap(\.humanLogin).first }
    struct Commits: Decodable { let nodes: [Node] }
    struct Node: Decodable { let commit: Commit }
    struct Commit: Decodable { let oid: String; let statusCheckRollup: Rollup? }
    struct Rollup: Decodable { let state: String }

    var id: String { "\(repository.nameWithOwner)#\(number)" }

    /// GitHub's combined CI result for the latest commit: SUCCESS, FAILURE, ERROR, PENDING,
    /// EXPECTED, or nil when the repo has no CI.
    var ciState: String? { commits.nodes.first?.commit.statusCheckRollup?.state }
    var ciFailed: Bool { ciState == "FAILURE" || ciState == "ERROR" }
    var ciRunning: Bool { ciState == "PENDING" || ciState == "EXPECTED" }
    /// Names the latest commit if its CI failed, so a new push that also fails counts as a new failure.
    var failingCommitKey: String? { ciFailed ? commits.nodes.first.map { "\(id)@\($0.commit.oid)" } : nil }
    var hasConflicts: Bool { mergeable == "CONFLICTING" }
    var mergeCheckPending: Bool { mergeable == "UNKNOWN" }
    /// CI failed or the branch conflicts with its base. Either way you have something to fix.
    var needsFix: Bool { ciFailed || hasConflicts }
}

/// One unread item from github.com/notifications.
struct GitHubNotification: Identifiable, Decodable {
    let id: String
    let reason: String
    let updatedAt: Date
    let repository: Repo
    let subject: Subject

    struct Repo: Decodable { let fullName: String }
    struct Subject: Decodable {
        let title: String
        let url: String?
        let type: String
    }

    /// Changes whenever GitHub bumps the thread, so new activity on an old thread counts as new.
    var version: String { "\(id)@\(Int(updatedAt.timeIntervalSince1970))" }

    /// The PR number, or nil for CI notices (they don't point at a PR).
    var prNumber: Int? { subject.url?.split(separator: "/").last.flatMap { Int($0) } }

    /// "owner/repo#123", matching `PullRequest.id`.
    var prKey: String? { prNumber.map { "\(repository.fullName)#\($0)" } }

    /// The API hands back api.github.com links, so rebuild the web page link.
    /// CI notices have no link at all, so they open the repo's Actions page.
    var webURL: URL {
        let repoPage = "https://github.com/\(repository.fullName)"
        guard let prNumber else { return URL(string: "\(repoPage)/actions")! }
        return URL(string: "\(repoPage)/pull/\(prNumber)")!
    }
}

/// Everything one poll learns from GitHub.
struct Snapshot {
    var myPRs: [PullRequest] = []
    /// Your 50 most recently updated PRs, open or not, keyed by "owner/repo#123".
    var myPRKeys: Set<String> = []
    /// Open PRs by someone else that you commented on or reviewed, newest activity first.
    var reviewingPRs: [PullRequest] = []
    /// Reviewing PRs where you did the latest thing, so the ball is in the author's court.
    var waitingOnAuthorPRKeys: Set<String> = []
    var notifications: [GitHubNotification] = []
    /// Someone else's PRs you commented on or reviewed, keyed by "owner/repo#123".
    var commentedPRs: [String: CommentedPR] = [:]
    var commentedPRKeys: Set<String> { Set(commentedPRs.keys) }
}

/// A PR by someone else that you commented on or reviewed.
struct CommentedPR: Decodable {
    let number: Int
    let title: String
    /// The latest commit. When it changes, someone pushed.
    let headRefOid: String
    let repository: PullRequest.Repo

    var key: String { "\(repository.nameWithOwner)#\(number)" }
}

struct GitHubError: Error {
    let message: String
}

/// Talks to GitHub through the `gh` CLI, so it reuses your existing login.
enum GitHub {
    /// Apps opened from Finder get a bare PATH, so use `gh_path` from the config, else Homebrew's spots.
    static var ghPath: String {
        let candidates = [WatchConfig.load().ghPath, "/opt/homebrew/bin/gh", "/usr/local/bin/gh"].compactMap { $0 }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/false"
    }

    private static let pullRequestQuery = """
    query {
      viewer { login }
      mine: search(query: "is:pr is:open author:@me archived:false sort:updated-desc", type: ISSUE, first: 20) {
        nodes { ...prFields }
      }
      myRecent: search(query: "is:pr author:@me archived:false sort:updated-desc", type: ISSUE, first: 50) {
        nodes { ... on PullRequest { number repository { nameWithOwner } } }
      }
      commented: search(query: "is:pr -author:@me commenter:@me sort:updated-desc", type: ISSUE, first: 50) {
        nodes { ...prKey }
      }
      reviewed: search(query: "is:pr -author:@me reviewed-by:@me sort:updated-desc", type: ISSUE, first: 50) {
        nodes { ...prKey }
      }
    }
    fragment prKey on PullRequest {
      ...prFields headRefOid
      timelineItems(last: 5, itemTypes: [ISSUE_COMMENT, PULL_REQUEST_REVIEW, PULL_REQUEST_COMMIT,
          REOPENED_EVENT, REVIEW_REQUESTED_EVENT, READY_FOR_REVIEW_EVENT, HEAD_REF_FORCE_PUSHED_EVENT]) {
        nodes {
          ... on IssueComment { author { login kind: __typename } }
          ... on PullRequestReview { author { login kind: __typename } }
          ... on PullRequestCommit { commit { author { user { login } } } }
          ... on ReopenedEvent { actor { login kind: __typename } }
          ... on ReviewRequestedEvent { actor { login kind: __typename } }
          ... on ReadyForReviewEvent { actor { login kind: __typename } }
          ... on HeadRefForcePushedEvent { actor { login kind: __typename } }
        }
      }
    }
    fragment prFields on PullRequest {
      number title url isDraft reviewDecision mergeable state updatedAt baseRefName headRefName
      repository { nameWithOwner }
      commits(last: 1) { nodes { commit { oid statusCheckRollup { state } } } }
    }
    """

    /// Runs `gh` with the given arguments and returns what it printed. Blocks, so call it off the main thread.
    static func run(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ghPath)
        process.arguments = arguments
        let output = Pipe(), errorOutput = Pipe()
        process.standardOutput = output
        process.standardError = errorOutput
        try process.run()
        let printed = output.fileHandleForReading.readDataToEndOfFile()
        let errorText = errorOutput.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: errorText, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitHubError(message: message.isEmpty ? "gh exited with status \(process.terminationStatus)" : message)
        }
        return printed
    }

    /// Fetches your PRs, PRs you commented on or reviewed, and unread PR notifications.
    static func fetchSnapshot() throws -> Snapshot {
        struct SearchResponse: Decodable {
            let data: Results
            struct Results: Decodable {
                let viewer: Viewer
                let mine: Search
                let myRecent: RefSearch
                let commented, reviewed: KeySearch
            }
            struct Viewer: Decodable { let login: String }
            struct Search: Decodable { let nodes: [PullRequest] }
            struct KeySearch: Decodable { let nodes: [CommentedNode] }
            struct RefSearch: Decodable { let nodes: [PRRef] }
            struct PRRef: Decodable { let number: Int; let repository: PullRequest.Repo }
        }
        /// Each commented/reviewed result feeds both the alerts (CommentedPR) and the panel (PullRequest).
        struct CommentedNode: Decodable {
            let pullRequest: PullRequest
            let commentedPR: CommentedPR
            init(from decoder: Decoder) throws {
                pullRequest = try PullRequest(from: decoder)
                commentedPR = try CommentedPR(from: decoder)
            }
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601

        let searchData = try run(["api", "graphql", "-f", "query=\(pullRequestQuery)"])
        let search = try decoder.decode(SearchResponse.self, from: searchData).data
        let notificationData = try run(["api", "notifications", "-X", "GET", "-f", "per_page=50"])
        let notifications = try decoder.decode([GitHubNotification].self, from: notificationData)
            .filter { $0.subject.type == "PullRequest" }

        let commentedNodes = search.commented.nodes + search.reviewed.nodes
        let commentedPRs = Dictionary(commentedNodes.map { ($0.commentedPR.key, $0.commentedPR) },
                                      uniquingKeysWith: { first, _ in first })
        let reviewingPRs = Dictionary(commentedNodes.map { ($0.pullRequest.id, $0.pullRequest) },
                                      uniquingKeysWith: { first, _ in first })
            .values.filter { $0.state == "OPEN" }
            .sorted { $0.updatedAt > $1.updatedAt }
        let waitingOnAuthorPRKeys = Set(reviewingPRs.filter { $0.lastHumanLogin == search.viewer.login }.map(\.id))
        let myPRKeys = Set(search.myRecent.nodes.map { "\($0.repository.nameWithOwner)#\($0.number)" })
        return Snapshot(myPRs: search.mine.nodes, myPRKeys: myPRKeys, reviewingPRs: reviewingPRs,
                        waitingOnAuthorPRKeys: waitingOnAuthorPRKeys, notifications: notifications, commentedPRs: commentedPRs)
    }

    private static let latestEventQuery = """
    query($owner: String!, $name: String!, $number: Int!) {
      viewer { login }
      repository(owner: $owner, name: $name) { pullRequest(number: $number) {
        merged
        timelineItems(last: 5, itemTypes: [ISSUE_COMMENT, PULL_REQUEST_REVIEW, PULL_REQUEST_COMMIT,
            MERGED_EVENT, CLOSED_EVENT, REOPENED_EVENT, REVIEW_REQUESTED_EVENT,
            READY_FOR_REVIEW_EVENT, HEAD_REF_FORCE_PUSHED_EVENT]) {
          nodes {
            eventType: __typename
            ... on IssueComment { id author { login kind: __typename } }
            ... on PullRequestReview { id state author { login kind: __typename } }
            ... on PullRequestCommit { id commit { author { user { login kind: __typename } } } }
            ... on MergedEvent { id actor { login kind: __typename } }
            ... on ClosedEvent { id actor { login kind: __typename } }
            ... on ReopenedEvent { id actor { login kind: __typename } }
            ... on ReviewRequestedEvent { id actor { login kind: __typename } }
            ... on ReadyForReviewEvent { id actor { login kind: __typename } }
            ... on HeadRefForcePushedEvent { id actor { login kind: __typename } }
          } } } } }
    """

    /// The latest thing a person (not a bot) did on a PR: comment, review, push, merge, ...
    /// Looks back 5 events, so a bot reviewing right after a push doesn't hide the push. Nil on errors.
    static func latestEvent(repo: String, number: Int) -> PREvent? {
        struct Response: Decodable {
            let data: Results
            struct Results: Decodable { let viewer: Viewer; let repository: Repository }
            struct Viewer: Decodable { let login: String }
            struct Repository: Decodable { let pullRequest: PR }
            struct PR: Decodable { let merged: Bool; let timelineItems: Items }
            struct Items: Decodable { let nodes: [Node] }
            struct Node: Decodable {
                let eventType: String
                let id: String?
                let state: String?
                let author, actor: PullRequest.Account?
                let commit: Commit?
            }
            struct Commit: Decodable { let author: CommitAuthor? }
            struct CommitAuthor: Decodable { let user: PullRequest.Account? }
        }
        let parts = repo.split(separator: "/", maxSplits: 1)
        guard parts.count == 2,
              let data = try? run(["api", "graphql", "-f", "owner=\(parts[0])", "-f", "name=\(parts[1])",
                                   "-F", "number=\(number)", "-f", "query=\(latestEventQuery)"]),
              let results = try? JSONDecoder().decode(Response.self, from: data).data,
              let node = results.repository.pullRequest.timelineItems.nodes.last(where: {
                  let account = $0.author ?? $0.actor ?? $0.commit?.author?.user
                  return account.map { !$0.isBot } ?? false
              }),
              let id = node.id else { return nil }
        // Merging logs a MergedEvent and then a ClosedEvent, so the close is really the merge.
        let pullRequest = results.repository.pullRequest
        let eventType = node.eventType == "ClosedEvent" && pullRequest.merged ? "MergedEvent" : node.eventType
        let account = node.author ?? node.actor ?? node.commit?.author?.user
        return PREvent(id: id, eventType: eventType, reviewState: node.state,
                       actorLogin: account?.login, actorIsBot: account?.isBot ?? false,
                       byViewer: account?.login == results.viewer.login)
    }
}

/// One thing that happened on a PR, used to write the alert heading.
struct PREvent {
    let id: String
    /// GitHub's type name, like IssueComment or PullRequestReview.
    let eventType: String
    /// APPROVED, CHANGES_REQUESTED, or COMMENTED. Only set for reviews.
    let reviewState: String?
    /// Nil when GitHub can't tie a pushed commit to an account.
    let actorLogin: String?
    let actorIsBot: Bool
    let byViewer: Bool

    /// Like "✅ alex approved". Nil if a bot did it or the person is unknown, so no alert goes out.
    /// Your own merges just say "Merged", because GitHub credits auto-merge to you too.
    var headline: String? {
        guard let actorLogin, !actorIsBot else { return nil }
        if byViewer && eventType == "MergedEvent" { return "🟣 Merged" }
        let (emoji, verb): (String, String)
        switch (eventType, reviewState) {
        case ("PullRequestReview", "APPROVED"): (emoji, verb) = ("✅", "approved")
        case ("PullRequestReview", "CHANGES_REQUESTED"): (emoji, verb) = ("🛑", "requested changes")
        case ("PullRequestReview", _): (emoji, verb) = ("💬", "reviewed")
        case ("IssueComment", _): (emoji, verb) = ("💬", "commented")
        case ("PullRequestCommit", _): (emoji, verb) = ("⬆️", "pushed")
        case ("HeadRefForcePushedEvent", _): (emoji, verb) = ("⬆️", "force-pushed")
        case ("MergedEvent", _): (emoji, verb) = ("🟣", "merged")
        case ("ClosedEvent", _): (emoji, verb) = ("⛔️", "closed")
        case ("ReopenedEvent", _): (emoji, verb) = ("🔄", "reopened")
        case ("ReviewRequestedEvent", _): (emoji, verb) = ("👀", "requested a review")
        case ("ReadyForReviewEvent", _): (emoji, verb) = ("👀", "marked ready for review")
        default: (emoji, verb) = ("🔔", "updated")
        }
        return "\(emoji) \(actorLogin) \(verb)"
    }
}
