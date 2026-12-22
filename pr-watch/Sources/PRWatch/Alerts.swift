import Foundation

/// Settings shared with the old pr-watch.sh, read from ~/.config/pr-watch/config.
/// Re-read on every poll, so edits apply within a minute.
struct WatchConfig {
    var notifyOnMyPRs = true
    var notifyOnCIFailures = true
    var notifyOnPRsICommented = true
    var notifyOnPushesToPRsICommented = true
    var notifyOnAllMentions = false
    var watchedReposPattern = "."
    /// Full path to `gh`, for installs outside Homebrew. Nil means look in Homebrew's folders.
    var ghPath: String?

    static func load() -> WatchConfig {
        var config = WatchConfig()
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/pr-watch/config")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return config }
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let parts = line.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "'\"")))
            }
            guard parts.count == 2 else { continue }
            let isYes = parts[1] == "yes"
            switch parts[0] {
            case "notify_on_my_prs": config.notifyOnMyPRs = isYes
            case "notify_on_ci": config.notifyOnCIFailures = isYes
            case "notify_on_prs_i_commented": config.notifyOnPRsICommented = isYes
            case "notify_on_pushes_to_prs_i_commented": config.notifyOnPushesToPRsICommented = isYes
            case "notify_on_all_mentions": config.notifyOnAllMentions = isYes
            case "watched_repos_pattern": config.watchedReposPattern = parts[1]
            case "gh_path": config.ghPath = (parts[1] as NSString).expandingTildeInPath
            default: break
            }
        }
        return config
    }

    func watches(repo: String) -> Bool {
        repo.range(of: watchedReposPattern, options: .regularExpression) != nil
    }
}

/// Decides which GitHub notifications become Mac alerts, and sends them.
enum Alerts {
    /// True if your settings say this notification deserves a Mac alert.
    /// CI failures don't come through here (see `Store.sendCIFailureAlerts`), and merge conflicts only show in the menu bar.
    static func shouldAlert(for item: GitHubNotification, config: WatchConfig, snapshot: Snapshot) -> Bool {
        guard config.watches(repo: item.repository.fullName) else { return false }
        // GitHub's reason flips from "author" to "comment" once you comment on your own PR,
        // so check who wrote the PR too.
        let isMyPR = item.reason == "author" || (item.prKey.map(snapshot.myPRKeys.contains) ?? false)
        if isMyPR { return config.notifyOnMyPRs }
        switch item.reason {
        case "mention" where config.notifyOnAllMentions, "team_mention" where config.notifyOnAllMentions:
            return true
        default:
            let isCommentedPR = item.prKey.map(snapshot.commentedPRKeys.contains) ?? false
            return config.notifyOnPRsICommented && isCommentedPR
        }
    }

    /// Longest PR title shown before it gets cut with "…".
    private static let maxTitleLength = 60

    /// Pops a two-line Mac notification: who did what, then the PR title.
    /// Uses terminal-notifier when installed so a click opens the PR.
    static func send(headline: String, prTitle: String, url: URL) {
        let shortTitle = prTitle.count > maxTitleLength
            ? prTitle.prefix(maxTitleLength - 1).trimmingCharacters(in: .whitespaces) + "…" : prTitle
        let process = Process()
        let notifierPath = ["/opt/homebrew/bin/terminal-notifier", "/usr/local/bin/terminal-notifier"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        if let notifierPath {
            process.executableURL = URL(fileURLWithPath: notifierPath)
            process.arguments = ["-title", headline, "-message", shortTitle, "-open", url.absoluteString]
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", "on run argv", "-e",
                                 "display notification (item 2 of argv) with title (item 1 of argv)",
                                 "-e", "end run", headline, shortTitle]
        }
        try? process.run()
    }
}

/// Which notifications you've already been alerted about or looked at in the menu.
/// Saved to disk so a restart doesn't replay old alerts.
struct SeenState: Codable {
    var alertedVersions: Set<String> = []
    var viewedVersions: Set<String> = []
    /// Latest commit we saw on each PR you commented on, keyed by "owner/repo#123".
    var commentedPRHeads: [String: String] = [:]
    /// The last event we alerted about on each PR, keyed by "owner/repo#123",
    /// so a bot bumping the thread doesn't repeat an old alert.
    var alertedEventIDs: [String: String] = [:]
    /// Commits on your open PRs whose CI was failing when last polled, as "owner/repo#123@commit".
    /// Nil until the first poll that tracks CI, so old failures aren't replayed as alerts.
    var failingCommitKeys: Set<String>?

    private static let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/state/pr-watch-app/seen.json")

    /// Nil on the very first run, before anything has been saved.
    static func load() -> SeenState? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(SeenState.self, from: data)
    }

    func save() {
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: Self.file)
    }
}

extension SeenState {
    /// Fills in missing fields with defaults, so a file saved by an older version still loads.
    init(from decoder: Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        alertedVersions = try saved.decodeIfPresent(Set<String>.self, forKey: .alertedVersions) ?? []
        viewedVersions = try saved.decodeIfPresent(Set<String>.self, forKey: .viewedVersions) ?? []
        commentedPRHeads = try saved.decodeIfPresent([String: String].self, forKey: .commentedPRHeads) ?? [:]
        alertedEventIDs = try saved.decodeIfPresent([String: String].self, forKey: .alertedEventIDs) ?? [:]
        failingCommitKeys = try saved.decodeIfPresent(Set<String>.self, forKey: .failingCommitKeys)
    }
}
