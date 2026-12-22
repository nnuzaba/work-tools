import AppKit

/// What the menu bar icon is saying, most urgent first.
enum BarState: Equatable {
    case offline
    /// Your PRs with failed CI or merge conflicts.
    case needsFix(count: Int)
    case ciRunning
    case alertsPaused(newCount: Int)
    case newActivity(count: Int)
    case allClear
}

/// Polls GitHub every minute and holds the latest results for the menu.
@MainActor
final class Store: ObservableObject {
    @Published private(set) var snapshot = Snapshot()
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var lastErrorMessage: String?
    /// GitHub blips a lot, so one failed poll isn't enough to show the offline icon.
    @Published private(set) var failedPollsInARow = 0
    @Published private(set) var refreshInFlight = false
    @Published private(set) var alertsPausedUntil: Date?
    @Published private(set) var seenState = SeenState()
    /// Re-read from ~/.config/pr-watch/config on every poll.
    @Published private(set) var watchConfig = WatchConfig.load()

    private let pollIntervalSeconds: TimeInterval = 60
    private var pollTimer: Timer?
    /// False until the first poll after a fresh install. That poll marks everything as
    /// already seen instead of replaying your whole inbox as alerts.
    private var hasSeenBaseline: Bool

    init() {
        let savedSeenState = SeenState.load()
        seenState = savedSeenState ?? SeenState()
        hasSeenBaseline = savedSeenState != nil
        refresh()
        pollTimer = Timer.scheduledTimer(withTimeInterval: pollIntervalSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        // The panel is this app's only window, so losing focus means it just closed.
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.markAllViewed() }
        }
    }

    var alertsPaused: Bool { alertsPausedUntil.map { $0 > Date() } ?? false }

    func toggleAlertPause() {
        alertsPausedUntil = alertsPaused ? nil : Date().addingTimeInterval(60 * 60)
    }

    func isNew(_ item: GitHubNotification) -> Bool { !seenState.viewedVersions.contains(item.version) }

    /// Notifications your config rules would alert you about. The badge counts only these,
    /// so the icon and the Mac alerts agree on what matters.
    var alertWorthyNotifications: [GitHubNotification] {
        snapshot.notifications.filter {
            Alerts.shouldAlert(for: $0, config: watchConfig, snapshot: snapshot)
        }
    }

    /// Called when the menu closes: everything you just saw stops counting as new.
    func markAllViewed() {
        guard hasSeenBaseline else { return }
        seenState.viewedVersions = Set(snapshot.notifications.map(\.version))
        seenState.save()
    }

    /// One PR that might get a Mac alert, once we know who did the latest thing on it.
    private struct PendingAlert {
        let repo, prTitle: String
        let prNumber: Int
        let url: URL
        var prKey: String { "\(repo)#\(prNumber)" }
    }

    /// Alerts about notifications and pushes that showed up since the last poll.
    private func sendAlerts(for freshSnapshot: Snapshot) {
        let freshVersions = Set(freshSnapshot.notifications.map(\.version))
        let unalertedItems = freshSnapshot.notifications.filter { !seenState.alertedVersions.contains($0.version) }
        let previousHeads = seenState.commentedPRHeads
        let previousFailingCommitKeys = seenState.failingCommitKeys
        seenState.alertedVersions = freshVersions
        seenState.commentedPRHeads = freshSnapshot.commentedPRs.mapValues(\.headRefOid)
        // Remember failures on PRs missing from this poll, so they don't alert again when they come back.
        let polledPRKeys = Set(freshSnapshot.myPRs.map(\.id))
        let failuresNotPolled = (previousFailingCommitKeys ?? []).filter { failingCommitKey in
            !polledPRKeys.contains { failingCommitKey.hasPrefix("\($0)@") }
        }
        seenState.failingCommitKeys = failuresNotPolled.union(freshSnapshot.myPRs.compactMap(\.failingCommitKey))
        let isBaselinePoll = !hasSeenBaseline
        if isBaselinePoll {
            seenState.viewedVersions = freshVersions
            hasSeenBaseline = true
        }
        seenState.save()
        watchConfig = WatchConfig.load()
        guard !isBaselinePoll, !alertsPaused else { return }

        let config = watchConfig
        if config.notifyOnCIFailures, let previousFailingCommitKeys {
            sendCIFailureAlerts(for: freshSnapshot.myPRs.filter { config.watches(repo: $0.repository.nameWithOwner) },
                                alreadyFailing: previousFailingCommitKeys)
        }
        var pendingAlerts: [PendingAlert] = []
        for item in unalertedItems {
            guard let prNumber = item.prNumber,
                  Alerts.shouldAlert(for: item, config: config, snapshot: freshSnapshot) else { continue }
            pendingAlerts.append(PendingAlert(repo: item.repository.fullName, prTitle: item.subject.title,
                                              prNumber: prNumber, url: item.webURL))
        }
        if config.notifyOnPushesToPRsICommented {
            for pr in freshSnapshot.commentedPRs.values where config.watches(repo: pr.repository.nameWithOwner) {
                guard let previousHead = previousHeads[pr.key], previousHead != pr.headRefOid else { continue }
                let commitsPage = URL(string: "https://github.com/\(pr.repository.nameWithOwner)/pull/\(pr.number)/commits")!
                pendingAlerts.append(PendingAlert(repo: pr.repository.nameWithOwner, prTitle: pr.title,
                                                  prNumber: pr.number, url: commitsPage))
            }
        }
        guard !pendingAlerts.isEmpty else { return }
        let myPRKeys = freshSnapshot.myPRKeys
        let previousAlertedEventIDs = seenState.alertedEventIDs
        Task.detached {
            var alertedEventIDs = previousAlertedEventIDs
            for alert in pendingAlerts {
                // One alert per event: skip it if we already alerted on it, or you or a bot did it (your PRs merging still count).
                guard let event = GitHub.latestEvent(repo: alert.repo, number: alert.prNumber),
                      alertedEventIDs[alert.prKey] != event.id,
                      !event.byViewer || (event.eventType == "MergedEvent" && myPRKeys.contains(alert.prKey)),
                      let headline = event.headline else { continue }
                alertedEventIDs[alert.prKey] = event.id
                Alerts.send(headline: headline, prTitle: alert.prTitle, url: alert.url)
            }
            await self.saveAlertedEventIDs(alertedEventIDs)
        }
    }

    /// Alerts once per failure. A re-run that fails again alerts again, because CI stops failing while it runs.
    private func sendCIFailureAlerts(for myPRs: [PullRequest], alreadyFailing: Set<String>) {
        for pr in myPRs {
            guard let failingCommitKey = pr.failingCommitKey, !alreadyFailing.contains(failingCommitKey) else { continue }
            Alerts.send(headline: "❌ CI failed", prTitle: pr.title, url: pr.url.appendingPathComponent("checks"))
        }
    }

    private func saveAlertedEventIDs(_ alertedEventIDs: [String: String]) {
        seenState.alertedEventIDs = alertedEventIDs
        seenState.save()
    }

    /// Starts a poll unless one is already running. On failure the old data stays on screen.
    func refresh() {
        guard !refreshInFlight else { return }
        refreshInFlight = true
        Task {
            let result = await Task.detached { Result { try GitHub.fetchSnapshot() } }.value
            switch result {
            case .success(let freshSnapshot):
                sendAlerts(for: freshSnapshot)
                snapshot = freshSnapshot
                lastErrorMessage = nil
                failedPollsInARow = 0
                lastCheckedAt = Date()
            case .failure(let error):
                lastErrorMessage = (error as? GitHubError)?.message ?? error.localizedDescription
                failedPollsInARow += 1
            }
            refreshInFlight = false
        }
    }

    var prsNeedingFix: [PullRequest] { snapshot.myPRs.filter(\.needsFix) }

    var barState: BarState {
        if failedPollsInARow >= 2 || (lastCheckedAt == nil && lastErrorMessage != nil) { return .offline }
        if !prsNeedingFix.isEmpty { return .needsFix(count: prsNeedingFix.count) }
        if snapshot.myPRs.contains(where: \.ciRunning) { return .ciRunning }
        let newItemCount = alertWorthyNotifications.filter(isNew).count
        if alertsPaused { return .alertsPaused(newCount: newItemCount) }
        return newItemCount > 0 ? .newActivity(count: newItemCount) : .allClear
    }

    /// The grey line at the top of the menu.
    var statusLine: String {
        let checkedText = lastCheckedAt.map { "checked at \($0.formatted(date: .omitted, time: .shortened))" }
            ?? "checking…"
        switch barState {
        case .offline: return "Can't reach GitHub · retrying every minute"
        case .needsFix:
            let failedCount = prsNeedingFix.filter(\.ciFailed).count
            let conflictCount = prsNeedingFix.filter(\.hasConflicts).count
            let problems = [failedCount > 0 ? "CI failed on \(failedCount)" : nil,
                            conflictCount > 0 ? "conflicts on \(conflictCount)" : nil].compactMap { $0 }
            return "\(problems.joined(separator: ", ")) · \(checkedText)"
        case .ciRunning: return "CI running · \(checkedText)"
        case .alertsPaused:
            let resumeTime = alertsPausedUntil?.formatted(date: .omitted, time: .shortened) ?? ""
            return "Alerts paused until \(resumeTime) · \(checkedText)"
        case .newActivity(let count): return "\(count) new · \(checkedText)"
        case .allClear: return "Nothing new · \(checkedText)"
        }
    }
}
