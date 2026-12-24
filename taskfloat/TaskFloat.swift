import AppKit
import Carbon
import Combine
import SwiftUI

/// One task on today's list. The stopwatch is running while `startedAt` is set.
/// A paused task normally drops back to Up next, unless `isPausedOnCard` keeps its card on screen.
struct TaskItem: Codable, Identifiable {
    var id = UUID()
    var title: String
    var seconds: TimeInterval = 0
    var startedAt: Date?
    var doneMinutes: Int?
    var isPausedOnCard: Bool?
    /// The longest the stopwatch has run without a stop, up to the last stop. Missing until the first one.
    var longestRunSeconds: TimeInterval?

    var showsAsCard: Bool { startedAt != nil || isPausedOnCard == true }

    func elapsed(at now: Date) -> TimeInterval {
        seconds + (startedAt.map { now.timeIntervalSince($0) } ?? 0)
    }

    /// The longest unbroken run, counting one still going. Time saved before runs were tracked counts as one run.
    func longestRun(at now: Date) -> TimeInterval {
        max(longestRunSeconds ?? seconds, startedAt.map { now.timeIntervalSince($0) } ?? 0)
    }
}

/// One day's tracked time, split by category. A task's category is the word before its colon ("dev: x" is dev).
/// Meeting time is typed in when the day ends, and counts toward the day's total.
struct DayStats: Identifiable {
    var date: Date
    var minutesByCategory: [String: Int] = [:]
    var meetingMinutes = 0
    /// The last day covered, which is later than `date` when a list was kept going over several days.
    var lastDate: Date
    var id: Date { date }
    var taskMinutes: Int { minutesByCategory.values.reduce(0, +) }
    var minutes: Int { taskMinutes + meetingMinutes }

    static func category(of title: String) -> String {
        guard let colon = title.firstIndex(of: ":") else { return "other" }
        let word = title[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        return word.isEmpty ? "other" : word
    }
}

/// Holds today's tasks and saves them to disk on every change. A fresh list starts only when the user asks.
@MainActor
final class TaskStore: ObservableObject {
    /// `lastDay` is missing from files saved before lists could span several days.
    private struct Saved: Codable { var day: String; var tasks: [TaskItem]; var lastDay: String? }

    @Published var tasks: [TaskItem] = [] { didSet { save() } }
    /// The day work on this list began. Only meaningful once a task has tracked time, so read `day` instead.
    private var firstWorkedDay = TaskStore.dayKey()
    /// The day this list counts toward: the day its first task was worked on, or the current day until then.
    /// So ending Tuesday on Tuesday night leaves the next list free to become Wednesday's.
    var day: String { hasTrackedWork ? firstWorkedDay : Self.dayKey() }
    /// The last day a timer ran on this list. Later than `day` when the list was kept going over several days.
    var lastDay: String {
        if tasks.contains(where: { $0.startedAt != nil }) { return max(day, Self.dayKey()) }
        return max(day, lastTimedDay ?? day)
    }
    private var lastTimedDay: String?
    private var hasTrackedWork: Bool {
        tasks.contains { $0.startedAt != nil || $0.seconds > 0 || $0.doneMinutes != nil }
    }
    private static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("TaskFloat")
    private static let stateFile = folder.appendingPathComponent("state.json")
    private static let daysFolder = folder.appendingPathComponent("days")

    /// One finished day as saved in days/<day>.json.
    /// `meetingMinutes` is missing from files saved before meetings were tracked.
    /// `lastDay` is set when the list ran past `day`. All its time counts toward `day`.
    private struct DayLog: Codable { var day: String; var tasks: [LoggedTask]; var meetingMinutes: Int?; var lastDay: String? }
    /// `longestRunMinutes` is missing from files saved before runs were tracked.
    private struct LoggedTask: Codable {
        var title: String
        var minutes: Int
        var isDone: Bool
        var longestRunMinutes: Int?
    }

    init() {
        try? FileManager.default.createDirectory(at: Self.daysFolder, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: Self.stateFile),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            firstWorkedDay = saved.day
            lastTimedDay = saved.lastDay
            tasks = saved.tasks
        }
    }

    /// The day a moment counts toward, as yyyy-MM-dd. The day flips at 4am, so a late-night session counts toward
    /// the day it started.
    static func dayKey(_ date: Date = Date()) -> String { keyFormatter.string(from: date.addingTimeInterval(-4 * 3600)) }

    private static let keyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = .autoupdatingCurrent
        return formatter
    }()

    /// "Thursday", or "Thu – Sat" for several days.
    static func dayName(_ first: Date, _ last: Date) -> String {
        if first >= last { return first.formatted(.dateTime.weekday(.wide)) }
        return "\(first.formatted(.dateTime.weekday())) – \(last.formatted(.dateTime.weekday()))"
    }

    /// "Thursday, Dec 24", or "Thu – Sat, Dec 24 – 26" for several days.
    static func dayTitle(_ first: Date, _ last: Date) -> String {
        let monthAndDay = DateIntervalFormatter()
        monthAndDay.dateTemplate = "MMMd"
        return "\(dayName(first, last)), \(monthAndDay.string(from: first, to: max(first, last)))"
    }

    /// The days this list covers, named for the screen.
    var listDayName: String { Self.dayName(Self.date(day), Self.date(lastDay)) }
    var listDayTitle: String { Self.dayTitle(Self.date(day), Self.date(lastDay)) }

    private static func date(_ key: String) -> Date { keyFormatter.date(from: key) ?? Date() }

    static func format(minutes: Int) -> String {
        minutes < 60 ? "\(minutes)m" : "\(minutes / 60)h \(minutes % 60)m"
    }

    /// Saves the list and the day's meeting time to history.md and days/<day>.json,
    /// drops done tasks, and zeroes out the unfinished ones so the next day starts fresh.
    func endDay(meetingMinutes: Int) {
        appendToHistory(meetingMinutes: meetingMinutes)
        saveDayLog(meetingMinutes: meetingMinutes)
        tasks = tasks.filter { $0.doneMinutes == nil }.map { TaskItem(title: $0.title) }
    }

    /// Adds a task to Up next and returns its id, or nil when the title is blank.
    @discardableResult
    func add(_ title: String) -> UUID? {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let task = TaskItem(title: trimmed)
        tasks.append(task)
        return task.id
    }

    /// Starts or resumes one task. Any other running task is paused but keeps its card, so only one clock runs.
    func start(_ id: UUID) {
        for other in tasks where other.id != id && other.startedAt != nil { pause(other.id, keepOnCard: true) }
        update(id) { task in
            if task.startedAt == nil { task.startedAt = Date() }
            task.isPausedOnCard = nil
        }
    }

    /// Stops the stopwatch. With `keepOnCard` the task stays up top as a paused card instead of going to Up next.
    func pause(_ id: UUID, keepOnCard: Bool) {
        update(id) { task in
            if task.startedAt != nil { lastTimedDay = Self.dayKey() }
            task.longestRunSeconds = task.longestRun(at: Date())
            task.seconds = task.elapsed(at: Date())
            task.startedAt = nil
            task.isPausedOnCard = keepOnCard ? true : nil
        }
    }

    /// Pauses every running task but leaves its card in place. Used when the screen or the Mac goes to sleep.
    func pauseAllOnCards() {
        for task in tasks where task.startedAt != nil { pause(task.id, keepOnCard: true) }
    }

    /// Stops the stopwatch and logs whole minutes.
    func complete(_ id: UUID) {
        update(id) { task in
            if task.startedAt != nil { lastTimedDay = Self.dayKey() }
            task.longestRunSeconds = task.longestRun(at: Date())
            task.seconds = task.elapsed(at: Date())
            task.startedAt = nil
            task.isPausedOnCard = nil
            task.doneMinutes = Int((task.seconds / 60).rounded())
        }
    }

    func reopen(_ id: UUID) { update(id) { $0.doneMinutes = nil } }

    func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { update(id) { $0.title = trimmed } }
    }

    /// Tasks sorted A to Z, ignoring case and reading numbers the way Finder does.
    var alphabetical: [TaskItem] {
        tasks.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// Tasks waiting in Up next, in the order the user put them. New tasks go to the bottom.
    var upNext: [TaskItem] { tasks.filter(Self.isUpNext) }

    private static func isUpNext(_ task: TaskItem) -> Bool { !task.showsAsCard && task.doneMinutes == nil }

    /// Moves a task to `position` in Up next (0 is the top). Cards and done tasks don't move.
    func moveInUpNext(_ id: UUID, to position: Int) {
        var queue = upNext
        guard let from = queue.firstIndex(where: { $0.id == id }) else { return }
        let task = queue.remove(at: from)
        queue.insert(task, at: min(max(position, 0), queue.count))
        // Refill the slots Up next tasks held in `tasks` with the new order, in one change so it saves once.
        var reordered = queue.makeIterator()
        tasks = tasks.map { Self.isUpNext($0) ? reordered.next()! : $0 }
    }

    func delete(_ id: UUID) { tasks.removeAll { $0.id == id } }

    /// The running task, or else a paused task whose card is still up.
    var currentTask: TaskItem? {
        alphabetical.first { $0.startedAt != nil } ?? alphabetical.first { $0.isPausedOnCard == true }
    }

    /// Today's list as plain text, used for history.md.
    func summary(meetingMinutes: Int = 0) -> String {
        let done = alphabetical.compactMap { t in t.doneMinutes.map { "- \(t.title) — \(Self.format(minutes: $0))" } }
        let open = alphabetical.filter { $0.doneMinutes == nil }
            .map { "- \($0.title) — \(Self.format(minutes: Int($0.elapsed(at: Date()) / 60)))" }
        let total = tasks.compactMap(\.doneMinutes).reduce(0, +)
        var lines = ["## \(day)" + (lastDay > day ? " to \(lastDay)" : ""), "Done (\(Self.format(minutes: total))):"] + done
        if !open.isEmpty { lines += ["In progress:"] + open }
        if meetingMinutes > 0 { lines += ["Meetings: \(Self.format(minutes: meetingMinutes))"] }
        return lines.joined(separator: "\n")
    }

    private func update(_ id: UUID, _ change: (inout TaskItem) -> Void) {
        // Settles the list's day just before its first tracked work. After that, `day` no longer moves.
        firstWorkedDay = day
        if let index = tasks.firstIndex(where: { $0.id == id }) { change(&tasks[index]) }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(Saved(day: day, tasks: tasks, lastDay: lastDay)) {
            try? data.write(to: Self.stateFile, options: .atomic)
        }
    }

    /// Writes the day's work to days/<day>.json, one entry per task with its minutes and whether it's done.
    /// Unstarted carry-over tasks are skipped. Ending the day twice on one day adds to the same file.
    private func saveDayLog(meetingMinutes: Int) {
        let now = Date()
        let entries = alphabetical
            .map { LoggedTask(title: $0.title, minutes: $0.doneMinutes ?? Int($0.elapsed(at: now) / 60), isDone: $0.doneMinutes != nil,
                              longestRunMinutes: Int($0.longestRun(at: now) / 60)) }
            .filter { $0.isDone || $0.minutes > 0 }
        guard !entries.isEmpty || meetingMinutes > 0 else { return }
        let url = Self.daysFolder.appendingPathComponent("\(day).json")
        var log = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(DayLog.self, from: $0) }
            ?? DayLog(day: day, tasks: [])
        log.tasks += entries
        log.meetingMinutes = (log.meetingMinutes ?? 0) + meetingMinutes
        if lastDay > (log.lastDay ?? day) { log.lastDay = lastDay }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(log) { try? data.write(to: url, options: .atomic) }
    }

    /// A timer that ran this long without a stop is one someone forgot, so stats leave its task out.
    static let forgottenTimerMinutes = 8 * 60

    /// The current day at midnight, by the same rules as `dayKey`: it flips at 4am.
    static func today() -> Date { date(dayKey()) }

    /// Minutes per day for `dayCount` days from `start`, from days/<day>.json plus today's live list.
    /// Days with nothing logged, including days still ahead, come back as 0. Also counts entries left out as forgotten timers.
    func days(from start: Date, count dayCount: Int) -> (days: [DayStats], skippedEntries: Int) {
        var skippedEntries = 0
        var minutesByDay: [String: [(title: String, minutes: Int, longestRun: Int)]] = [:]
        var meetingMinutesByDay: [String: Int] = [:]
        var lastDayByDay = [day: lastDay]
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.daysFolder, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            guard let log = (try? Data(contentsOf: file)).flatMap({ try? JSONDecoder().decode(DayLog.self, from: $0) }) else { continue }
            minutesByDay[log.day, default: []] += log.tasks.map { ($0.title, $0.minutes, $0.longestRunMinutes ?? $0.minutes) }
            meetingMinutesByDay[log.day, default: 0] += log.meetingMinutes ?? 0
            lastDayByDay[log.day] = max(lastDayByDay[log.day] ?? log.day, log.lastDay ?? log.day)
        }
        let now = Date()
        minutesByDay[day, default: []] += tasks.map {
            ($0.title, $0.doneMinutes ?? Int($0.elapsed(at: now) / 60), Int($0.longestRun(at: now) / 60))
        }

        let days = (0..<dayCount).map { offset -> DayStats in
            let date = Calendar.current.date(byAdding: .day, value: offset, to: start) ?? start
            let key = Self.keyFormatter.string(from: date)
            var stats = DayStats(date: date, meetingMinutes: meetingMinutesByDay[key] ?? 0,
                                 lastDate: lastDayByDay[key].map(Self.date) ?? date)
            for entry in minutesByDay[key] ?? [] {
                if entry.longestRun >= Self.forgottenTimerMinutes { skippedEntries += 1; continue }
                stats.minutesByCategory[DayStats.category(of: entry.title), default: 0] += entry.minutes
            }
            return stats
        }
        return (days, skippedEntries)
    }

    private func appendToHistory(meetingMinutes: Int) {
        guard !tasks.isEmpty || meetingMinutes > 0 else { return }
        let url = Self.folder.appendingPathComponent("history.md")
        let entry = Data((summary(meetingMinutes: meetingMinutes) + "\n\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(entry)
            try? handle.close()
        } else {
            try? entry.write(to: url)
        }
    }
}

/// Screen-only state for the panel. It's a class because the Command Line Tools can't build `@State`.
@MainActor
final class PanelState: ObservableObject {
    @Published var draft = ""
    @Published var showTodo = false
    @Published var showDone = false
    /// True while the panel shows past days' hours instead of today's list.
    @Published var showStats = false
    /// True while the panel asks for the day's meeting hours before ending the day.
    @Published var endDayPromptShown = false
    @Published var meetingHoursDraft = ""
    @Published var renamingTaskID: UUID?
    @Published var renameDraft = ""
    /// The Up next row a dragged task is hovering over, so that row can show where the task will land.
    @Published var upNextDropTargetID: UUID?
    /// True while the full panel is dropped down from the island. False while it's the closed strip.
    @Published var isPanelOpen = false
    /// The notch's width and the menu bar's height on the island's screen. The width is 0 on a screen with no notch.
    @Published var islandNotchWidth: CGFloat = 0
    @Published var islandStripHeight: CGFloat = 32
    /// How tall the task list is in full, and the most room it may take before it scrolls.
    @Published var listContentHeight: CGFloat = 0
    @Published var maxListHeight: CGFloat = 500

    /// Fits the island to the notch and menu bar of `screen`.
    func measureIsland(on screen: NSScreen?) {
        guard let screen else { return }
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            islandNotchWidth = screen.frame.width - left.width - right.width
        } else {
            islandNotchWidth = 0
        }
        islandStripHeight = max(screen.frame.maxY - screen.visibleFrame.maxY, 24)
        maxListHeight = max(screen.visibleFrame.height - 220, 200)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// The gradients task cards are drawn with. Each task keeps one, picked from its id.
let cardGradients: [[Color]] = [[0xFF5C8F, 0xFF9E45], [0x805CFF, 0x3DA1FF], [0x00C2AD, 0x73DB57], [0xF04DDB, 0x8566FF]]
    .map { $0.map(Color.init(hex:)) }

/// Shrinks a button a little while it's held down, so every click feels answered.
struct Pressable: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// How often the icon's never-ending animations redraw. The screen draws them, not the app, so their cost shows up
/// under WindowServer: at the laptop's full 120 frames a second, the fire cost it about 18% CPU. Slow motion like
/// this still looks smooth at 15.
let iconAnimationFrameRate = CAFrameRateRange(minimum: 10, maximum: 15, preferred: 15)

/// A small flickering fire, drawn in code so the app needs no image files.
/// Three flame layers stretch and sway out of step. They're Core Animation layers, which the system animates
/// on its own, so the app does almost no work per frame. Redrawing in SwiftUI cost about 5-7% CPU nonstop.
final class FireView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addFlame(width: 22, height: 26, colors: [0xFF3D00, 0xFF8A00], seconds: 0.45, swayDegrees: 5)
        addFlame(width: 15, height: 19, colors: [0xFF8A00, 0xFFD43B], seconds: 0.34, swayDegrees: -7)
        addFlame(width: 8, height: 11, colors: [0xFFE680, 0xFFFFFF], seconds: 0.27, swayDegrees: 9)
    }

    required init?(coder: NSCoder) { fatalError("FireView is only made in code") }

    /// Adds one flame: a bottom-to-top gradient cut to a teardrop, standing 6 points above the bottom edge.
    /// Different `seconds` per flame keep the flames from moving in sync.
    private func addFlame(width: CGFloat, height: CGFloat, colors: [UInt32], seconds: Double, swayDegrees: CGFloat) {
        let pixelScale = NSScreen.main?.backingScaleFactor ?? 2
        let flame = CAGradientLayer()
        flame.colors = colors.map { CGColor(red: CGFloat($0 >> 16 & 0xFF) / 255, green: CGFloat($0 >> 8 & 0xFF) / 255,
                                            blue: CGFloat($0 & 0xFF) / 255, alpha: 1) }
        flame.bounds = CGRect(x: 0, y: 0, width: width, height: height)
        flame.anchorPoint = CGPoint(x: 0.5, y: 0)
        flame.position = CGPoint(x: 20, y: 6)
        flame.contentsScale = pixelScale
        let teardrop = CAShapeLayer()
        teardrop.path = Self.teardropPath(width: width, height: height)
        teardrop.contentsScale = pixelScale
        flame.mask = teardrop

        let flicker = CABasicAnimation(keyPath: "transform")
        flicker.fromValue = Self.flameTransform(widthScale: 1.05, heightScale: 0.88, degrees: -swayDegrees)
        flicker.toValue = Self.flameTransform(widthScale: 0.92, heightScale: 1.15, degrees: swayDegrees)
        flicker.duration = seconds
        flicker.autoreverses = true
        flicker.repeatCount = .infinity
        flicker.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        flicker.isRemovedOnCompletion = false
        flicker.preferredFrameRateRange = iconAnimationFrameRate
        flame.add(flicker, forKey: "flicker")
        layer?.addSublayer(flame)
    }

    /// A teardrop with a round bottom and a pointed tip. Layer y runs upward, so the tip is at `height`.
    private static func teardropPath(width: CGFloat, height: CGFloat) -> CGPath {
        let tip = CGPoint(x: width / 2, y: height)
        let shoulderY = height * 0.55
        let path = CGMutablePath()
        path.move(to: tip)
        path.addCurve(to: CGPoint(x: width / 2, y: 0),
                      control1: CGPoint(x: width, y: shoulderY), control2: CGPoint(x: width, y: 0))
        path.addCurve(to: tip, control1: CGPoint(x: 0, y: 0), control2: CGPoint(x: 0, y: shoulderY))
        return path
    }

    private static func flameTransform(widthScale: CGFloat, heightScale: CGFloat, degrees: CGFloat) -> NSValue {
        NSValue(caTransform3D: CATransform3DRotate(CATransform3DMakeScale(widthScale, heightScale, 1), degrees * .pi / 180, 0, 0, 1))
    }
}

/// Puts a `FireView` into SwiftUI: 40 points square, times `scale`.
struct FlickeringFire: NSViewRepresentable {
    var scale: CGFloat = 1

    func makeNSView(context: Context) -> FireView {
        let fire = FireView(frame: NSRect(x: 0, y: 0, width: 40 * scale, height: 40 * scale))
        fire.layer?.sublayerTransform = CATransform3DMakeScale(scale, scale, 1)
        return fire
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: FireView, context: Context) -> CGSize? {
        CGSize(width: 40 * scale, height: 40 * scale)
    }

    func updateNSView(_ view: FireView, context: Context) {}
}

/// How much time on the running task's clock between celebrations.
let celebrationInterval: TimeInterval = 5 * 60

/// The animations that can play when a task reaches a whole `celebrationInterval`.
enum Celebration: String, CaseIterable {
    /// Paper pieces popping out of the island, then falling.
    case confetti
    /// Round bursts of sparks going off around the top half of the screen.
    case fireworks
    /// Gold glitter drifting down from the whole top edge of the screen.
    case glitter
}

/// Plays celebrations in a clear, click-through window that covers the island's screen and is only on screen
/// while one plays. Core Animation moves the pieces on its own.
@MainActor
final class CelebrationPlayer {
    private let window: NSWindow
    private var lastPlayed: Celebration?

    init() {
        window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let view = NSView()
        view.wantsLayer = true
        window.contentView = view
    }

    /// Plays a random celebration, never the same one twice in a row. `island` is a window frame.
    func playRandom(from island: NSRect) {
        if let next = Celebration.allCases.filter({ $0 != lastPlayed }).randomElement() { play(next, from: island) }
    }

    func play(_ celebration: Celebration, from island: NSRect) {
        guard let screen = islandScreen()?.frame, let canvas = window.contentView?.layer else { return }
        lastPlayed = celebration
        window.setFrame(screen, display: false)
        // Everything one celebration draws goes in its own layer, so it can all be removed at once.
        let stage = CALayer()
        stage.frame = CGRect(origin: .zero, size: screen.size)
        canvas.addSublayer(stage)
        window.orderFrontRegardless()

        let islandEdge = CGRect(x: island.midX - screen.minX - island.width * 0.4, y: island.minY - screen.minY,
                                width: island.width * 0.8, height: 0)
        switch celebration {
        case .confetti:
            emit(cardGradients.joined().map(Self.confettiPiece), along: islandEdge, for: 0.35, on: stage)
        case .glitter:
            let topEdge = CGRect(x: 0, y: screen.height, width: screen.width, height: 0)
            emit([0xFFD43B, 0xFFF3BF, 0xFFA94D].map { Self.glitterPiece(Color(hex: $0)) }, along: topEdge, for: 1.5, on: stage)
        case .fireworks:
            for (index, colors) in (cardGradients + cardGradients).shuffled().enumerated() {
                let center = CGRect(x: screen.width * .random(in: 0.15...0.85), y: screen.height * .random(in: 0.5...0.85),
                                    width: 0, height: 0)
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(index) * 0.3) { [weak self] in
                    self?.emit(colors.map(Self.spark), along: center, for: 0.1, on: stage)
                }
            }
        }
        // Long enough for the slowest celebration's last piece to fade.
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            stage.removeFromSuperlayer()
            if canvas.sublayers?.isEmpty ?? true { self?.window.orderOut(nil) }
        }
    }

    /// Throws out pieces for `duration` seconds from anywhere along `line`, or from one point when it has no width.
    private func emit(_ pieces: [CAEmitterCell], along line: CGRect, for duration: TimeInterval, on stage: CALayer) {
        let emitter = CAEmitterLayer()
        emitter.emitterShape = line.width > 0 ? .line : .point
        emitter.emitterPosition = CGPoint(x: line.midX, y: line.midY)
        emitter.emitterSize = CGSize(width: line.width, height: 1)
        emitter.beginTime = CACurrentMediaTime()
        emitter.emitterCells = pieces
        stage.addSublayer(emitter)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { emitter.birthRate = 0 }
    }

    /// A small spinning rectangle that shoots out and falls. Layer y runs upward, so negative is down.
    private static func confettiPiece(_ color: Color) -> CAEmitterCell {
        let cell = piece(NSSize(width: 8, height: 4)) { rect in
            NSColor(color).setFill()
            rect.fill()
        }
        cell.birthRate = 30
        cell.lifetime = 4.5
        cell.velocity = 420
        cell.velocityRange = 200
        cell.emissionRange = .pi * 2
        cell.yAcceleration = -650
        cell.spin = 4
        cell.spinRange = 8
        cell.scale = 1.2
        cell.scaleRange = 0.5
        cell.alphaSpeed = -0.2
        return cell
    }

    /// A dot that drifts down and shrinks away.
    private static func glitterPiece(_ color: Color) -> CAEmitterCell {
        let cell = dot(color)
        cell.birthRate = 80
        cell.lifetime = 4
        cell.velocity = 80
        cell.velocityRange = 60
        cell.emissionLongitude = -.pi / 2
        cell.emissionRange = .pi / 4
        cell.yAcceleration = -60
        cell.scaleRange = 0.5
        cell.scaleSpeed = -0.12
        cell.alphaSpeed = -0.25
        return cell
    }

    /// A spark that flies straight out from the burst's center, so together they make a round firework.
    private static func spark(_ color: Color) -> CAEmitterCell {
        let cell = dot(color)
        cell.birthRate = 700
        cell.lifetime = 1.8
        cell.velocity = 170
        cell.velocityRange = 90
        cell.emissionRange = .pi * 2
        cell.yAcceleration = -90
        cell.scaleSpeed = -0.4
        cell.alphaSpeed = -0.55
        return cell
    }

    private static func dot(_ color: Color) -> CAEmitterCell {
        piece(NSSize(width: 7, height: 7)) { rect in
            NSColor(color).setFill()
            NSBezierPath(ovalIn: rect).fill()
        }
    }

    private static func piece(_ size: NSSize, draw: @escaping (NSRect) -> Void) -> CAEmitterCell {
        let cell = CAEmitterCell()
        cell.contents = NSImage(size: size, flipped: false) { rect in
            draw(rect)
            return true
        }.cgImage(forProposedRect: nil, context: nil, hints: nil)
        return cell
    }
}

/// Running tasks get big colorful cards. Up next and Done fold away under tappable headers.
struct ContentView: View {
    @ObservedObject var store: TaskStore
    @ObservedObject var ui: PanelState
    @FocusState private var renameFieldFocused: Bool
    @FocusState private var meetingHoursFieldFocused: Bool

    /// The whole app lives in one island at the top middle of the screen, hugging the notch.
    /// Closed, it's a strip with the current task's name and time. Clicked, the full panel drops down from it.
    /// It's black while a task runs, and bright yellow while nothing runs, to nag you to start something.
    var body: some View {
        let cornerRadius: CGFloat = ui.isPanelOpen ? 28 : 16
        let isIdle = !store.tasks.contains { $0.startedAt != nil }
        Group {
            if ui.isPanelOpen { fullPanel } else { islandStrip(store.currentTask) }
        }
        .background(isIdle ? Color(hex: 0xFFD43B) : Color.black, in: UnevenRoundedRectangle(bottomLeadingRadius: cornerRadius,
                                                            bottomTrailingRadius: cornerRadius, style: .continuous))
        // Ideal size, not the window's: the window is resized to fit this, so it can't size this.
        .fixedSize()
        // Waits a turn before resizing, since resizing the window mid-layout can make layout loop forever.
        .onGeometryChange(for: CGSize.self) { $0.size } action: { islandSize in
            DispatchQueue.main.async {
                (NSApp.windows.first { $0 is FloatingPanel } as? FloatingPanel)?.place(contentSize: islandSize)
            }
        }
        .ignoresSafeArea()
        .fontDesign(.rounded)
        .environment(\.colorScheme, isIdle ? .light : .dark)
    }

    /// The closed island. The middle is left empty for the notch, or kept small on a screen without one.
    private func islandStrip(_ current: TaskItem?) -> some View {
        let isRunning = current?.startedAt != nil
        let openCardCount = store.tasks.filter(\.showsAsCard).count
        let sideWidth: CGFloat = 170
        return Button { openPanel() } label: {
            HStack(spacing: 0) {
                HStack(spacing: 7) {
                    if isRunning { FlickeringFire(scale: 0.5) } else { Image(systemName: "pause.circle.fill").font(.system(size: 14)) }
                    Text(current?.title ?? "Nothing running").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                }
                .frame(width: sideWidth, alignment: .leading)
                Color.clear.frame(width: max(ui.islandNotchWidth, 12))
                HStack(spacing: 6) {
                    if openCardCount > 1 {
                        Text("\(openCardCount)").font(.system(size: 10, weight: .heavy))
                            .frame(minWidth: 16, minHeight: 16).background(Circle().fill(Color(hex: 0xE5383B)))
                    }
                    if let current { islandClock(current, size: 13) }
                }
                .frame(width: sideWidth, alignment: .trailing)
            }
            .padding(.horizontal, 14)
            .frame(height: ui.islandStripHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(Pressable())
    }

    /// The task's time so far, ticking every second. Orange while it runs, plain text color while paused.
    private func islandClock(_ task: TaskItem, size: CGFloat) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Text(clock(task.elapsed(at: context.date)))
                .font(.system(size: size, weight: .semibold)).monospacedDigit()
                .foregroundStyle(task.startedAt != nil ? Color(hex: 0xFF9E45) : Color.primary)
        }
    }

    /// Clicking the strip focuses the panel, which drops the full panel down (see `showIslandWhenUnfocused`).
    private func openPanel() {
        ui.isPanelOpen = true
        NSApp.windows.first { $0 is FloatingPanel }?.makeKey()
    }

    @ViewBuilder private var fullPanel: some View {
        let sorted = store.alphabetical
        let cardTasks = sorted.filter(\.showsAsCard)
        let todo = store.upNext
        let done = sorted.filter { $0.doneMinutes != nil }
        let doneTotal = TaskStore.format(minutes: done.compactMap(\.doneMinutes).reduce(0, +))
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(ui.showStats ? "Last 2 weeks" : store.listDayTitle).font(.title3.bold()).allowsHitTesting(false)
                if !done.isEmpty && !ui.showStats {
                    Text("🔥 \(doneTotal)").font(.caption.bold()).foregroundStyle(.orange)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.orange.opacity(0.2), in: Capsule())
                        .allowsHitTesting(false)
                }
                Spacer()
                Group {
                    Button { act { ui.showStats.toggle() } } label: {
                        Image(systemName: ui.showStats ? "list.bullet" : "chart.bar.fill")
                    }
                    .help(ui.showStats ? "Back to the list" : "Hours on past days")
                    Button {
                        ui.meetingHoursDraft = ""
                        act { ui.endDayPromptShown = true }
                    } label: { Image(systemName: "moon.zzz.fill") }
                        .help("End \(store.listDayTitle): log it, clear Done, and reset the timers")
                    Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }.help("Quit")
                }
                .foregroundStyle(.secondary)
            }
            if ui.endDayPromptShown { endDayPrompt }
            if ui.showStats { statsView } else { todayList(cardTasks: cardTasks, todo: todo, done: done, doneTotal: doneTotal) }
        }
        .buttonStyle(Pressable())
        // Starts below the notch and menu bar, which cover the top of the island.
        .padding(.top, ui.islandStripHeight + 8)
        .padding([.horizontal, .bottom], 16)
        .frame(width: 440)
    }

    /// Last week and this week's tracked hours, one bar per day, and where the time went by category.
    /// Weeks run Saturday to Friday. A list kept going over several days is one bar, on the day it started.
    /// Weekend hours add to a week's total, but the daily average still divides by weekdays only, so weekend work
    /// counts as extra. Read from disk on each draw, which is cheap.
    @ViewBuilder private var statsView: some View {
        let today = TaskStore.today()
        // Calendar weekdays run 1 (Sunday) to 7 (Saturday), so this is 0 on Saturday, 1 on Sunday, and so on.
        let daysSinceSaturday = Calendar.current.component(.weekday, from: today) % 7
        let thisWeekStart = Calendar.current.date(byAdding: .day, value: -daysSinceSaturday, to: today) ?? today
        let lastWeekStart = Calendar.current.date(byAdding: .day, value: -7, to: thisWeekStart) ?? today
        let twoWeeks = store.days(from: lastWeekStart, count: 14)
        let days = twoWeeks.days
        let skippedEntries = twoWeeks.skippedEntries
        let lastWeek = Array(days.prefix(7))
        let thisWeek = Array(days.suffix(7))
        let thisWeekWeekdaysSoFar = thisWeek.filter { $0.date <= today && !Calendar.current.isDateInWeekend($0.date) }.count
        // Empty days inside a several-day list's stretch get no bar of their own.
        let bars = days.filter { day in
            day.minutes > 0 || !days.contains { $0.date < day.date && day.date <= $0.lastDate }
        }
        let firstBarThisWeek = bars.first { $0.date >= thisWeekStart }?.id
        let tallestDay = max(days.map(\.minutes).max() ?? 0, 60)
        let categories = days.flatMap { day in day.minutesByCategory.map { ($0.key, $0.value) } + [("meetings", day.meetingMinutes)] }
            .reduce(into: [String: Int]()) { totals, entry in totals[entry.0, default: 0] += entry.1 }
            .filter { $0.value > 0 }.sorted { $0.value > $1.value }
        let weekdayFormatter = Self.dateFormatter("EEEEE")
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                weekTile("Last week", lastWeek, weekdays: 5)
                weekTile("This week", thisWeek, weekdays: thisWeekWeekdaysSoFar)
            }
            HStack(alignment: .bottom, spacing: 5) {
                ForEach(bars) { day in
                    // A wider gap between the two weeks.
                    if day.id == firstBarThisWeek { Color.clear.frame(width: 6) }
                    let isWeekend = Calendar.current.isDateInWeekend(day.date)
                    VStack(spacing: 4) {
                        Text(day.minutes > 0 ? String(format: "%.1f", Double(day.minutes) / 60) : "")
                            .font(.system(size: 9, weight: .semibold)).monospacedDigit().foregroundStyle(.secondary)
                        // Meetings stack on top of task time in their own color.
                        VStack(spacing: 0) {
                            if day.meetingMinutes > 0 {
                                Rectangle().fill(LinearGradient(colors: meetingGradient, startPoint: .bottom, endPoint: .top))
                                    .frame(height: CGFloat(day.meetingMinutes) / CGFloat(tallestDay) * 110)
                            }
                            Rectangle().fill(LinearGradient(colors: cardGradients[0], startPoint: .bottom, endPoint: .top))
                                .frame(height: max(CGFloat(day.taskMinutes) / CGFloat(tallestDay) * 110, 2))
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .opacity(isWeekend ? 0.5 : 1)
                        Text(weekdayFormatter.string(from: day.date)
                             + (day.lastDate > day.date ? "–" + weekdayFormatter.string(from: day.lastDate) : ""))
                            .font(.caption2.bold()).fixedSize()
                            .foregroundStyle(isWeekend ? .tertiary : .secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .help("\(TaskStore.dayTitle(day.date, day.lastDate)): \(TaskStore.format(minutes: day.minutes))"
                          + (day.meetingMinutes > 0 ? ", \(TaskStore.format(minutes: day.meetingMinutes)) of it meetings" : ""))
                }
            }
            .frame(height: 150, alignment: .bottom)
            ForEach(categories.prefix(6), id: \.key) { category, minutes in
                HStack(spacing: 8) {
                    Text(category).frame(width: 80, alignment: .leading).lineLimit(1)
                    GeometryReader { space in
                        Capsule().fill(LinearGradient(colors: category == "meetings" ? meetingGradient : cardGradients[1],
                                                      startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(space.size.width * CGFloat(minutes) / CGFloat(categories[0].value), 4))
                    }
                    .frame(height: 8)
                    Text(TaskStore.format(minutes: minutes)).monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: 60, alignment: .trailing)
                }
                .font(.caption)
            }
            if skippedEntries > 0 {
                Text("Left out \(skippedEntries) task\(skippedEntries == 1 ? "" : "s") whose timer ran over 8h without a stop, likely left running.")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    private let meetingGradient = cardGradients[2]

    /// Asks how many hours of meetings the day had, then ends the day. Return ends it, Escape backs out.
    private var endDayPrompt: some View {
        HStack(spacing: 8) {
            Text("\(store.listDayName) meeting hours")
            TextField("0", text: $ui.meetingHoursDraft).textFieldStyle(.plain).frame(width: 40)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .focused($meetingHoursFieldFocused)
                .onAppear { meetingHoursFieldFocused = true }
                .onSubmit { finishEndingDay() }
                .onExitCommand { act { ui.endDayPromptShown = false } }
            Spacer()
            Button("Cancel") { act { ui.endDayPromptShown = false } }.foregroundStyle(.secondary)
            Button("End \(store.listDayName)") { finishEndingDay() }.bold().disabled(draftMeetingMinutes == nil)
        }
        .font(.callout)
        .padding(10)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// The typed hours as minutes, or nil unless it's a number from 0 to 24. Blank means no meetings.
    private var draftMeetingMinutes: Int? {
        let text = ui.meetingHoursDraft.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if text.isEmpty { return 0 }
        guard let hours = Double(text), (0...24).contains(hours) else { return nil }
        return Int((hours * 60).rounded())
    }

    private func finishEndingDay() {
        guard let meetingMinutes = draftMeetingMinutes else { return }
        act {
            store.endDay(meetingMinutes: meetingMinutes)
            ui.endDayPromptShown = false
        }
    }

    private static func dateFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = format
        return formatter
    }

    /// A week's total, and its average per weekday: the whole week's minutes, weekends included, over `weekdays`.
    private func weekTile(_ label: String, _ week: [DayStats], weekdays: Int) -> some View {
        let total = week.map(\.minutes).reduce(0, +)
        let weekendMinutes = week.filter { Calendar.current.isDateInWeekend($0.date) }.map(\.minutes).reduce(0, +)
        return VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased()).font(.caption2.bold()).tracking(0.6).foregroundStyle(.secondary)
            Text(TaskStore.format(minutes: total)).font(.title3.bold()).monospacedDigit()
            Text("\(TaskStore.format(minutes: total / max(weekdays, 1))) a day"
                 + (weekendMinutes > 0 ? " · +\(TaskStore.format(minutes: weekendMinutes)) weekend" : ""))
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// Today's add field, running cards, Up next and Done.
    @ViewBuilder private func todayList(cardTasks: [TaskItem], todo: [TaskItem], done: [TaskItem], doneTotal: String) -> some View {
            HStack(spacing: 6) {
                Image(systemName: "plus").foregroundStyle(.secondary)
                TextField("Add a task  ·  ⌘↩ starts it", text: $ui.draft).textFieldStyle(.plain)
                    .onSubmit { addDraft(startNow: false) }
                    // Command-Return never reaches onSubmit, so a hidden shortcut button catches it.
                    .background(Button("") { addDraft(startNow: true) }.keyboardShortcut(.return, modifiers: .command).hidden())
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if cardTasks.isEmpty {
                        emptyCard(next: todo.first)
                    } else {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            VStack(spacing: 8) { ForEach(cardTasks) { taskCard($0, now: context.date) } }
                        }
                    }
                    if !todo.isEmpty {
                        section("Up next", detail: "\(todo.count)", isOpen: $ui.showTodo)
                        if ui.showTodo { ForEach(Array(todo.enumerated()), id: \.element.id) { todoRow($1, position: $0) } }
                    }
                    if !done.isEmpty {
                        section("Done", detail: "\(done.count) · \(doneTotal)", isOpen: $ui.showDone)
                        if ui.showDone { ForEach(done) { doneRow($0) } }
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { ui.listContentHeight = $0 }
            }
            // The list shows in full until it would run off the screen, then scrolls.
            .frame(height: min(ui.listContentHeight, ui.maxListHeight))
    }

    /// A big card for a task that's running, or paused but kept on screen. Paused cards fade a bit.
    private func taskCard(_ task: TaskItem, now: Date) -> some View {
        let isRunning = task.startedAt != nil
        return HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                titleOrRenameField(task).font(.headline).lineLimit(2)
                Text(clock(task.elapsed(at: now)) + (isRunning ? "" : " · paused"))
                    .font(.callout.weight(.medium)).monospacedDigit().opacity(0.8)
            }
            Spacer()
            if isRunning {
                roundButton("pause.fill", help: "Pause") { act { store.pause(task.id, keepOnCard: true) } }
            } else {
                roundButton("play.fill", help: "Resume") { startAndFoldUpNext(task.id) }
            }
            roundButton("arrow.down.to.line", help: "Pause and move to Up next") {
                act { store.pause(task.id, keepOnCard: false) }
            }
            roundButton("checkmark", help: "Mark done") { act { store.complete(task.id) } }
        }
        .opacity(isRunning ? 1 : 0.75)
        .foregroundStyle(.white)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: colors(task), startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: colors(task)[0].opacity(0.45), radius: 8, y: 3)
        .transition(.scale(scale: 0.95).combined(with: .opacity))
        .contextMenu { menu(task) }
    }

    private func emptyCard(next: TaskItem?) -> some View {
        VStack(spacing: 8) {
            Text(next == nil ? "Add a task to get rolling 🚀" : "Nothing running").foregroundStyle(.secondary)
            if let next {
                Button { startAndFoldUpNext(next.id) } label: {
                    Label("Start \(next.title)", systemImage: "play.fill").lineLimit(1)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(LinearGradient(colors: colors(next), startPoint: .leading, endPoint: .trailing),
                                    in: Capsule())
                }
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity)
        .padding(14)
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.15), style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
    }

    /// Each task keeps the same card gradient, picked from its id.
    private func colors(_ task: TaskItem) -> [Color] {
        cardGradients[Int(task.id.uuid.0) % cardGradients.count]
    }

    /// One Up next row. Drag a row onto another to take its spot in the queue.
    private func todoRow(_ task: TaskItem, position: Int) -> some View {
        HStack(spacing: 8) {
            Circle().fill(LinearGradient(colors: colors(task), startPoint: .top, endPoint: .bottom))
                .frame(width: 8, height: 8)
            titleOrRenameField(task).lineLimit(1)
            Spacer()
            if task.seconds > 0 { Text(TaskStore.format(minutes: Int(task.seconds / 60))).foregroundStyle(.secondary) }
            Button { startAndFoldUpNext(task.id) } label: { Image(systemName: "play.fill").foregroundStyle(colors(task)[0]) }
                .help("Start")
        }
        .font(.callout)
        .padding(.leading, 4)
        .padding(.vertical, 2)
        .background(Color.primary.opacity(ui.upNextDropTargetID == task.id ? 0.12 : 0),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .draggable(task.id.uuidString) { Text(task.title).font(.callout).padding(6) }
        .dropDestination(for: String.self) { droppedIDs, _ in
            guard let id = droppedIDs.first.flatMap(UUID.init(uuidString:)) else { return false }
            act { store.moveInUpNext(id, to: position) }
            return true
        } isTargeted: { isOver in
            if isOver { ui.upNextDropTargetID = task.id } else if ui.upNextDropTargetID == task.id { ui.upNextDropTargetID = nil }
        }
        .contextMenu {
            if position > 0 { Button("Move to top") { act { store.moveInUpNext(task.id, to: 0) } } }
            menu(task)
        }
    }

    private func doneRow(_ task: TaskItem) -> some View {
        HStack(spacing: 8) {
            Button { act { store.reopen(task.id) } } label: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                .help("Move back to Up next")
            Text(task.title).strikethrough().lineLimit(1)
            Spacer()
            Text(TaskStore.format(minutes: task.doneMinutes ?? 0)).monospacedDigit()
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .contextMenu { menu(task) }
    }

    private func section(_ title: String, detail: String, isOpen: Binding<Bool>) -> some View {
        Button { withAnimation(.easeOut(duration: 0.2)) { isOpen.wrappedValue.toggle() } } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right").rotationEffect(.degrees(isOpen.wrappedValue ? 90 : 0))
                Text(title.uppercased()).tracking(0.8)
                Text(detail).foregroundStyle(.tertiary)
                Spacer()
            }
            .font(.caption.bold())
            .foregroundStyle(.secondary)
        }
        .padding(.top, 4)
    }

    private func roundButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .bold))
                .frame(width: 30, height: 30).background(.white.opacity(0.25), in: Circle())
        }
        .help(help)
    }

    @ViewBuilder private func menu(_ task: TaskItem) -> some View {
        if task.doneMinutes == nil {
            Button("Rename") { startRenaming(task) }
            Button("Mark done") { act { store.complete(task.id) } }
        }
        Button("Delete") { act { store.delete(task.id) } }
    }

    /// The task's name, or a text box while it's being renamed. Double-click a name to rename it.
    /// Return or clicking away saves, and Escape cancels.
    @ViewBuilder private func titleOrRenameField(_ task: TaskItem) -> some View {
        if ui.renamingTaskID == task.id {
            TextField("Task name", text: $ui.renameDraft).textFieldStyle(.plain)
                .focused($renameFieldFocused)
                .onAppear { renameFieldFocused = true }
                .onSubmit { finishRenaming(task.id, save: true) }
                .onExitCommand { finishRenaming(task.id, save: false) }
                .onChange(of: renameFieldFocused) { if !renameFieldFocused { finishRenaming(task.id, save: true) } }
        } else {
            Text(task.title).onTapGesture(count: 2) { startRenaming(task) }
        }
    }

    private func startRenaming(_ task: TaskItem) {
        if let current = ui.renamingTaskID { finishRenaming(current, save: true) }
        ui.renameDraft = task.title
        ui.renamingTaskID = task.id
        NSApp.windows.first { $0 is FloatingPanel }?.makeKey()
    }

    /// Ignores calls for a task that isn't the one being renamed, such as a late focus change from an old text box.
    private func finishRenaming(_ id: UUID, save: Bool) {
        guard ui.renamingTaskID == id else { return }
        if save { act { store.rename(id, to: ui.renameDraft) } }
        ui.renamingTaskID = nil
    }

    /// Runs a list change with a quick spring so tasks glide between sections instead of jumping.
    private func act(_ change: () -> Void) { withAnimation(.spring(duration: 0.3, bounce: 0.2)) { change() } }

    /// Return adds the draft to Up next. Command-Return adds it and starts it right away.
    private func addDraft(startNow: Bool) {
        if let id = store.add(ui.draft), startNow { startAndFoldUpNext(id) }
        ui.draft = ""
    }

    /// Starts or resumes a task and folds Up next away so the running card has room.
    private func startAndFoldUpNext(_ id: UUID) {
        act {
            store.start(id)
            ui.showTodo = false
        }
    }

    private func clock(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}

/// The screen the island lives on: the one with a notch if there is one, else the main screen with the menu bar.
@MainActor func islandScreen() -> NSScreen? {
    NSScreen.screens.first { $0.auxiliaryTopLeftArea != nil } ?? NSScreen.screens.first
}

/// An always-on-top window at the top middle of the screen, over the menu bar, that shows on every Space,
/// including over full-screen apps. Clicking it does not pull focus away from the app you are working in.
/// It's always exactly the size of its SwiftUI content, which `place(contentSize:)` sets.
final class FloatingPanel: NSPanel {
    init(content: NSView) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 300, height: 32),
                   // Borderless, so the system doesn't round the top corners that meet the screen's edge.
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "Today"
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isFloatingPanel = true
        // Set after `isFloatingPanel`, which resets the level. The floating level sits under the menu bar.
        level = .statusBar
        hidesOnDeactivate = false
        hasShadow = true
        // A clear window lets the island's rounded bottom corners show the desktop behind them.
        isOpaque = false
        backgroundColor = .clear
        isMovable = false
        contentView = content
    }

    override var canBecomeKey: Bool { true }

    /// AppKit would push the window down out of the menu bar, where the island sits on purpose.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// Sizes the window to the island and centers it at the very top of the island's screen.
    func place(contentSize: NSSize) {
        guard let area = islandScreen()?.frame else { return }
        let origin = NSPoint(x: area.midX - contentSize.width / 2, y: area.maxY - contentSize.height)
        setFrame(NSRect(origin: origin, size: contentSize), display: true)
    }

    /// This app has no menu bar, so Cmd+X/C/V/A/Z would do nothing in the text field. Send them by hand.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let actions: [String: Selector] = [
            "x": #selector(NSText.cut(_:)), "c": #selector(NSText.copy(_:)), "v": #selector(NSText.paste(_:)),
            "a": #selector(NSText.selectAll(_:)), "z": Selector(("undo:")),
        ]
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let action = actions[event.charactersIgnoringModifiers ?? ""],
           NSApp.sendAction(action, to: nil, from: self) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: FloatingPanel?
    private var store: TaskStore?
    private var menuBarItem: NSStatusItem?
    private var toggleHotKey: EventHotKeyRef?
    private var celebrations: CelebrationPlayer?
    private var celebrationTimer: Timer?
    private var tasksWatcher: AnyCancellable?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let ui = PanelState()
        let store = TaskStore()
        self.store = store
        let hosting = NSHostingView(rootView: ContentView(store: store, ui: ui))
        // The window is sized to the island by `place(contentSize:)`, not by the hosting view.
        hosting.sizingOptions = []
        // The window sits under the notch and menu bar on purpose, so their safe area would only add empty space.
        hosting.safeAreaRegions = []
        let panel = FloatingPanel(content: hosting)
        panel.orderFrontRegardless()
        self.panel = panel
        addMenuBarItem()
        registerToggleHotKey()
        showIslandWhenUnfocused(panel, ui: ui)
        followScreenChanges(panel, ui: ui)
        let celebrations = CelebrationPlayer()
        self.celebrations = celebrations
        tasksWatcher = store.$tasks.sink { [weak self] tasks in self?.scheduleCelebration(for: tasks) }
        // For trying one out: `--celebrate-now` plays a random celebration, `--celebrate-now fireworks` that one.
        if let flag = CommandLine.arguments.firstIndex(of: "--celebrate-now") {
            let named = CommandLine.arguments.dropFirst(flag + 1).first.flatMap(Celebration.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                if let named { celebrations.play(named, from: panel.frame) } else { celebrations.playRandom(from: panel.frame) }
            }
        }
        let workspaceEvents = NSWorkspace.shared.notificationCenter
        for sleepEvent in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            workspaceEvents.addObserver(self, selector: #selector(pauseAllForSleep), name: sleepEvent, object: nil)
        }
    }

    /// Drops the full panel down while the panel is the focused window, and closes it back to the strip
    /// once you click into another window. It starts closed, since it starts unfocused.
    @MainActor private func showIslandWhenUnfocused(_ panel: FloatingPanel, ui: PanelState) {
        let events = NotificationCenter.default
        events.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { _ in
            MainActor.assumeIsolated {
                ui.measureIsland(on: islandScreen())
                ui.isPanelOpen = false
            }
        }
        events.addObserver(forName: NSWindow.didBecomeKeyNotification, object: panel, queue: .main) { _ in
            MainActor.assumeIsolated { ui.isPanelOpen = true }
        }
        ui.measureIsland(on: islandScreen())
        ui.isPanelOpen = false
    }

    /// Moves the island back to the notch when a monitor is plugged in, unplugged or rearranged.
    /// Without this, unplugging the monitor the island sat on leaves it off every screen.
    @MainActor private func followScreenChanges(_ panel: FloatingPanel, ui: PanelState) {
        let events = NotificationCenter.default
        events.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                ui.measureIsland(on: islandScreen())
                // Next turn, so a size change from the new measurements has settled first.
                DispatchQueue.main.async { panel.place(contentSize: panel.frame.size) }
            }
        }
    }

    /// Sets a one-shot timer for the next whole `celebrationInterval` on the running task's clock, so one
    /// lands at 0:05:00, 0:10:00 and so on. Any change to the tasks sets it again; with nothing running, there's none.
    private func scheduleCelebration(for tasks: [TaskItem]) {
        celebrationTimer?.invalidate()
        guard let running = tasks.first(where: { $0.startedAt != nil }) else { return }
        let wait = celebrationInterval - running.elapsed(at: Date()).truncatingRemainder(dividingBy: celebrationInterval)
        celebrationTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel, let store = self.store else { return }
                if panel.isVisible { self.celebrations?.playRandom(from: panel.frame) }
                self.scheduleCelebration(for: store.tasks)
            }
        }
    }

    /// Pauses every running task when the display or the whole Mac goes to sleep, so idle time isn't counted.
    @objc func pauseAllForSleep() {
        MainActor.assumeIsolated { store?.pauseAllOnCards() }
    }

    /// Hides the panel if it's showing, or brings it back if it's hidden.
    @objc func togglePanel() {
        guard let panel else { return }
        if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
    }

    /// A menu bar icon that shows or hides the panel, so it's easy to find again after hiding it.
    private func addMenuBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "checklist", accessibilityDescription: "Show or hide TaskFloat")
        item.button?.toolTip = "Show or hide TaskFloat (⌃⌥T)"
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        menuBarItem = item
    }

    /// Makes Control+Option+T show or hide the panel from any app.
    /// Uses the old Carbon hotkey API because it works without asking for Accessibility permission.
    private func registerToggleHotKey() {
        var pressEvent = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, delegatePointer in
            let delegate = Unmanaged<AppDelegate>.fromOpaque(delegatePointer!).takeUnretainedValue()
            MainActor.assumeIsolated { delegate.togglePanel() }
            return noErr
        }, 1, &pressEvent, Unmanaged.passUnretained(self).toOpaque(), nil)
        let hotKeyID = EventHotKeyID(signature: OSType(0x5446_4C54), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_T), UInt32(controlKey | optionKey), hotKeyID,
                            GetApplicationEventTarget(), 0, &toggleHotKey)
    }
}
