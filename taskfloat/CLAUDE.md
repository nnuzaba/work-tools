# TaskFloat

A floating always-on-top task timer. The whole app is one file, `TaskFloat.swift`, built with `swiftc` (Command Line Tools only, no Xcode project).

## Build and relaunch

```bash
./build.sh && pkill -x TaskFloat; open -g TaskFloat.app
```

`TaskFloat.app` is gitignored. The copy the user runs day to day is the one in the main checkout, so after landing a change, rebuild and relaunch there, not from a worktree that will be deleted. Task state lives in `~/Library/Application Support/TaskFloat/` and survives restarts.

## How the panel behaves

- It's an `NSPanel` with `.nonactivatingPanel`: it can be the key window while another app stays frontmost.
- **It's one island at the top middle of the screen**, black while a task runs and bright yellow while nothing runs, over the menu bar, hugging the notch. It goes on the screen with a notch, or else the main screen. The window is borderless (so the top corners stay square) at the `.statusBar` level (the floating level sits under the menu bar). Set the level after `isFloatingPanel`, which resets it.
- **Closed**, when the panel isn't the key window, it's a strip: the current task's name left of the notch, its time right of it. On a screen with no notch the middle gap shrinks to 12pt.
- **Open**, once clicked (the panel becomes key), the full panel drops down from it. Clicking another window closes it again. There are no themes, no dragging and no saved frame: the window is always exactly its SwiftUI content's size, placed by `place(contentSize:)`. The task list grows until it would run off the screen, then scrolls.
- **A list's day** is set when its first task is started, not when the last list was ended, and stays put until End day. Days flip at 4am. A list kept going over several days (a weekend, a holiday) is one entry: it shows the whole range, and all its time counts toward the day it started.
- **A random celebration** (confetti, fireworks or glitter, never the same twice in a row) plays at every whole 5 minutes on the running task's clock (`CelebrationPlayer`), in a click-through window that's only up while it plays. To add one, add a `Celebration` case. One one-shot timer is set again on every task change, so nothing ticks while idle.

## Gotchas

- Never resize the window during a SwiftUI layout pass. Do it on the next run-loop turn (`DispatchQueue.main.async`), or layout loops forever and the app freezes.
- `hosting.safeAreaRegions = []` matters: without it, the notch and menu bar's safe area adds empty space to the island.
- `@State` doesn't build with the Command Line Tools, so screen state lives in the `PanelState` class.
- Animations that never stop belong in Core Animation layers (`FireView`), not SwiftUI. A `TimelineView` or `phaseAnimator` fire cost 5-7% CPU nonstop; the same fire as `CABasicAnimation`s costs 0%. Measure with `ps -o %cpu= -p $(pgrep -x TaskFloat)`.
- A pointing-hand cursor over the old round icon was tried (a tracking-area `NSView` with `.activeAlways`) and never showed, so it was removed.

## Checking a change without touching the user's screen

- `screencapture -o -l <windowID> out.png` grabs just the TaskFloat window. Get the ID from `CGWindowListCopyWindowInfo`, filtered by owner name `TaskFloat`.
- `open -g TaskFloat.app --args --celebrate-now fireworks` plays that celebration a second after launch. Leave the name off for a random one.
- To see the app with an empty list without touching the user's tasks, run the binary with `CFFIXED_USER_HOME=<empty folder>`.
- Window bounds from `CGWindowListCopyWindowInfo` can lag for a few seconds after a resize, so check the screenshot size too.

## History

Before TaskFloat moved into work-tools, it was its own repo at `~/repos/taskfloat`. Transcripts of those sessions are in `~/.claude/projects/*-repos-taskfloat/*.jsonl`, and they're the only record of changes made before the move.
