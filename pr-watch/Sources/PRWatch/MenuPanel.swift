import AppKit
import ServiceManagement
import SwiftUI

/// One clickable line in the panel: colored icon, title, and a grey detail line.
struct PanelRowItem: Identifiable {
    let id: String
    let title: String
    let detail: String
    let octicon: Octicon
    let tint: Color
    let url: URL
    /// How far the row sits under the PR it's stacked on. 0 for the bottom of a stack or a lone PR.
    var stackDepth = 0
}

/// A PR placed in display order, plus where it sits in its stack.
struct StackedPR {
    let pr: PullRequest
    let depth: Int
    /// "stack 2/3", or nil when the PR isn't part of a stack.
    let stackLabel: String?
}

/// Puts stacked PRs next to each other. A PR is stacked on another when its base branch is the
/// other PR's branch, in the same repo. Each stack takes the spot of its highest PR in `prs`,
/// and lists its PRs from the bottom of the stack up.
func groupedByStack(_ prs: [PullRequest]) -> [StackedPR] {
    func branchKey(_ repo: String, _ branch: String) -> String { "\(repo):\(branch)" }
    let prByBranch = Dictionary(prs.map { (branchKey($0.repository.nameWithOwner, $0.headRefName), $0) },
                                uniquingKeysWith: { first, _ in first })
    func parent(of pr: PullRequest) -> PullRequest? {
        prByBranch[branchKey(pr.repository.nameWithOwner, pr.baseRefName)].flatMap { $0.id == pr.id ? nil : $0 }
    }
    var childrenByID: [String: [PullRequest]] = [:]
    for pr in prs { if let parent = parent(of: pr) { childrenByID[parent.id, default: []].append(pr) } }

    var placedIDs: Set<String> = []
    var result: [StackedPR] = []
    for pr in prs where !placedIDs.contains(pr.id) {
        // Walk down to the bottom of the stack. The visited set guards against branch loops.
        var root = pr
        var visitedIDs: Set<String> = [pr.id]
        while let next = parent(of: root), visitedIDs.insert(next.id).inserted { root = next }

        var stack: [(PullRequest, Int)] = []
        func collect(_ node: PullRequest, depth: Int) {
            guard placedIDs.insert(node.id).inserted else { return }
            stack.append((node, depth))
            for child in childrenByID[node.id] ?? [] { collect(child, depth: depth + 1) }
        }
        collect(root, depth: 0)
        for (index, (stackedPR, depth)) in stack.enumerated() {
            let label = stack.count > 1 ? "stack \(index + 1)/\(stack.count)" : nil
            result.append(StackedPR(pr: stackedPR, depth: depth, stackLabel: label))
        }
    }
    return result
}

/// The dropdown under the menu bar icon, drawn by hand so it matches the design
/// (two-line rows, colored status icons) instead of a plain system menu.
struct MenuPanel: View {
    @ObservedObject var store: Store
    /// Plain `@State` needs a SwiftUI macro that only ships with Xcode, so view state lives here.
    @StateObject private var panelState = PanelState()

    private let rowsShownBeforeShowMore = 3
    private let maxRowsWhenExpanded = 15

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            PanelDivider()
            section("Your PRs", rows: yourPRRows)
            section("Reviewing", rows: reviewingRows)
            footer
        }
        .padding(5)
        .frame(width: 340)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("PR Watch").font(.system(size: 13, weight: .semibold))
            Text(store.statusLine)
                .font(.system(size: 11))
                .foregroundStyle(store.barState == .offline ? Color.red : Color.secondary)
            if let errorMessage = store.lastErrorMessage {
                Text(errorMessage).font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func section(_ title: String, rows: [PanelRowItem]) -> some View {
        if !rows.isEmpty {
            let isExpanded = panelState.expandedSectionTitles.contains(title)
            let visibleCount = isExpanded ? min(rows.count, maxRowsWhenExpanded) : rowsShownBeforeShowMore
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 2)
            ForEach(rows.prefix(visibleCount)) { row in
                PanelRow(panelState: panelState, octicon: row.octicon, tint: row.tint, title: row.title, detail: row.detail,
                         stackDepth: row.stackDepth) {
                    NSWorkspace.shared.open(row.url)
                }
            }
            if rows.count > rowsShownBeforeShowMore {
                let hiddenCount = min(rows.count, maxRowsWhenExpanded) - rowsShownBeforeShowMore
                PanelRow(panelState: panelState, icon: isExpanded ? "chevron.up" : "chevron.down", tint: .secondary,
                         title: isExpanded ? "Show less" : "Show \(hiddenCount) more") {
                    if isExpanded { panelState.expandedSectionTitles.remove(title) } else { panelState.expandedSectionTitles.insert(title) }
                }
            }
            PanelDivider()
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            PanelRow(panelState: panelState, icon: "arrow.clockwise", title: store.refreshInFlight ? "Refreshing…" : "Refresh now",
                     shortcutHint: "⌘R") { store.refresh() }
                .keyboardShortcut("r")
            PanelRow(panelState: panelState, icon: store.alertsPaused ? "bell" : "bell.slash",
                     title: store.alertsPaused ? "Resume alerts" : "Pause alerts for 1 hour") { store.toggleAlertPause() }
            PanelRow(panelState: panelState, icon: "arrow.up.forward.square", title: "Open GitHub notifications") {
                NSWorkspace.shared.open(URL(string: "https://github.com/notifications")!)
            }
            let opensAtLogin = SMAppService.mainApp.status == .enabled
            PanelRow(panelState: panelState, icon: opensAtLogin ? "checkmark.square" : "square", title: "Open at login") {
                try? opensAtLogin ? SMAppService.mainApp.unregister() : SMAppService.mainApp.register()
                store.objectWillChange.send()
            }
            PanelDivider()
            PanelRow(panelState: panelState, icon: "power", title: "Quit PR Watch", shortcutHint: "⌘Q") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
    }

    private var yourPRRows: [PanelRowItem] {
        groupedByStack(store.snapshot.myPRs.sorted { urgencyRank($0) < urgencyRank($1) }).map { stacked in
            let (octicon, tint, detail) = statusSummary(for: stacked.pr)
            return rowItem(for: stacked, octicon: octicon, tint: tint, status: detail)
        }
    }

    /// Open PRs you've weighed in on. Waiting on your review comes first, then waiting
    /// on the author, then approved. Within each group, the newest activity stays on top.
    private var reviewingRows: [PanelRowItem] {
        let sortedPRs = store.snapshot.reviewingPRs
            .enumerated()
            .sorted { (reviewingRank($0.element), $0.offset) < (reviewingRank($1.element), $1.offset) }
            .map(\.element)
        return groupedByStack(sortedPRs).map { stacked in
                let pr = stacked.pr
                // Approved PRs get the usual status. Otherwise just say whose turn it is:
                // yours (they acted last) or the author's (you acted last).
                let (octicon, tint, detail): (Octicon, Color, String) = switch reviewingRank(pr) {
                case 0: (.waitingOnReview, GitHubColor.accent, "waiting on review")
                case 1: (.waitingOnAuthor, GitHubColor.neutral, "waiting on author")
                default: statusSummary(for: pr)
                }
                return rowItem(for: stacked, octicon: octicon, tint: tint, status: detail)
            }
    }

    private func rowItem(for stacked: StackedPR, octicon: Octicon, tint: Color, status: String) -> PanelRowItem {
        let pr = stacked.pr
        let detailParts = [shortName(pr.id), stacked.stackLabel, status].compactMap { $0 }
        return PanelRowItem(id: pr.id, title: pr.title, detail: detailParts.joined(separator: " · "),
                            octicon: octicon, tint: tint, url: pr.url, stackDepth: stacked.depth)
    }

    /// 0 = waiting on your review, 1 = waiting on the author, 2 = approved.
    private func reviewingRank(_ pr: PullRequest) -> Int {
        if pr.reviewDecision == "APPROVED" { return 2 }
        return store.snapshot.waitingOnAuthorPRKeys.contains(pr.id) ? 1 : 0
    }

    /// Drops the owner ("PromiseNetwork/promisepay#12" → "promisepay#12") so the status fits.
    private func shortName(_ fullName: String) -> String {
        fullName.split(separator: "/", maxSplits: 1).last.map(String.init) ?? fullName
    }

    /// Orders your PRs so the ones that need you come first and drafts sink to the bottom.
    private func urgencyRank(_ pr: PullRequest) -> Int {
        if pr.needsFix { return 0 }
        if pr.reviewDecision == "CHANGES_REQUESTED" { return 1 }
        if pr.ciRunning { return 2 }
        if pr.reviewDecision == "APPROVED" { return 3 }
        return pr.isDraft ? 5 : 4
    }

    private func statusSummary(for pr: PullRequest) -> (octicon: Octicon, tint: Color, detail: String) {
        if pr.ciFailed && pr.hasConflicts { return (.failed, GitHubColor.failed, "CI failed · merge conflicts") }
        if pr.ciFailed { return (.failed, GitHubColor.failed, "CI failed") }
        if pr.hasConflicts { return (.conflicts, GitHubColor.failed, "merge conflicts") }
        if pr.ciRunning { return (.running, GitHubColor.pending, "CI running") }
        if pr.isDraft { return (.draftPullRequest, GitHubColor.neutral, "draft") }
        switch pr.reviewDecision {
        case "APPROVED": return (.approved, GitHubColor.open, "approved")
        case "CHANGES_REQUESTED": return (.changesRequested, GitHubColor.failed, "changes requested")
        default: return (.pullRequest, GitHubColor.open, "waiting on review")
        }
    }
}

/// A full-width button row that highlights on hover, like a menu item.
struct PanelRow: View {
    @ObservedObject var panelState: PanelState
    /// An SF Symbol name, used when there's no Octicon (the footer actions).
    var icon: String = "circle"
    var octicon: Octicon? = nil
    var tint: Color = .primary
    let title: String
    var detail: String? = nil
    var shortcutHint: String? = nil
    /// Indents stacked PRs under the PR they build on. Capped so deep stacks still fit.
    var stackDepth = 0
    let action: () -> Void

    private var isHovered: Bool { panelState.hoveredRowKey == hoverKey }
    private var hoverKey: String { "\(title)|\(detail ?? "")" }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if stackDepth > 0 {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, CGFloat(min(stackDepth, 3) - 1) * 12)
                }
                Group {
                    if let octicon {
                        octicon.image.resizable().frame(width: 16, height: 16)
                    } else {
                        Image(systemName: icon).font(.system(size: 14))
                    }
                }
                .foregroundStyle(tint)
                .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
                    if let detail {
                        Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if let shortcutHint {
                    Text(shortcutHint).font(.system(size: 11)).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, detail == nil ? 5 : 6)
            .contentShape(Rectangle())
            .background(isHovered ? Color.accentColor.opacity(0.18) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering { panelState.hoveredRowKey = hoverKey }
            else if isHovered { panelState.hoveredRowKey = nil }
        }
    }
}

/// Which sections are expanded and which row the mouse is over.
final class PanelState: ObservableObject {
    @Published var expandedSectionTitles: Set<String> = []
    @Published var hoveredRowKey: String?
}

struct PanelDivider: View {
    var body: some View {
        Divider().padding(.horizontal, 6).padding(.vertical, 4)
    }
}
