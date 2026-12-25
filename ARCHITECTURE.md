# Architecture

Groundbar is one SwiftPM executable target (`Sources/Groundbar`), an AppKit agent app (`LSUIElement`)
that draws SwiftUI views inside borderless panels. It builds with the Command Line Tools alone.

## Layers

Dependencies point down. Views read stores; presenters own panels; services talk to the system.

| Layer | Files | Job |
| --- | --- | --- |
| App | `main.swift`, `AppDelegate.swift` | Launch, `--snapshot` mode, welcome window |
| Composition root | `TaskbarController.swift` | Owns the stores and presenters, one bar per display, hotkeys, task-button clicks, theme changes |
| Presenters | `FlyoutPresenter.swift`, `PreviewPresenter.swift`, `Toast.swift`, `FullScreen.swift`, `Panels.swift` | Panels above the bar and when they show or hide |
| Views | `TaskbarView`, `StartMenuView`, `Flyouts` (calendar, quick settings), `PreviewView`, `Settings`, `Welcome`, seasonal decor (`Halloween`, `Christmas`, `Santa`, `Decor`) | SwiftUI and Core Animation |
| Stores | `TaskbarModel`, `AppCatalog`, `FileIndex`, `CryptoTicker` (`Crypto.swift`), `SystemStatus`, `Updater`, `PreviewModel` | `ObservableObject`s on the main actor |
| Services | `WindowService` (Accessibility, window scan off the main thread), `WindowEvents` (Accessibility notifications that trigger a rescan, instead of polling), `DockBadges` (unread counts read from the Dock), `Spaces` (windows on other desktops and in full screen, through two private CoreGraphics calls), `ScreenCapture`, `HotKeys`, `Log`, `Theme`, `Localization`, `Assets` | System APIs |
| Debug | `Snapshot.swift` (`--snapshot`, `Demo`) | Repeatable pictures of every surface |

## The presenters

Each presenter owns one kind of panel and everything that decides when it shows. They get the display
to use and the appearance as closures from `TaskbarController`, so they never reach back into it.

- `FlyoutPresenter`: Start, calendar, quick settings and Bitcoin. One at a time; closes on an outside
  click, Escape, or the same toggle again. `flyouts.toggle(kind, anchor:size:content:)`, `flyouts.close()`.
- `PreviewPresenter`: the window list over a task button. Hover delay (0.45 s), hide delay (0.3 s),
  sticky picker on click. Owns `PreviewModel`.
- `ToastPresenter`: the notice above the right end of the bar, six seconds or a click.
- `FullScreenWatcher`: reports which displays the front app fills (the controller hides those bars) and
  where one of its windows reaches under the bar.
- `BarAutoHider` (`AutoHide.swift`): the auto-hide setting. Decides per display whether the bar is tucked
  away and brings it back when the pointer touches the bottom edge of the screen.

Views and features reach the app through `TaskbarController.shared` (for example
`TaskbarController.shared.flyouts.close()`).

## Threads

Everything UI is `@MainActor`. Accessibility scans (`WindowScanner`), the full-screen window-list check,
system status reads and network requests run off the main thread and report back on it.

## Proving a refactor changed nothing

`swift test` (needs Xcode) covers only version comparison and release links. For the rest, demo mode (`GROUNDBAR_DEMO=1`) uses fixed
apps, files, prices and dates, and `--snapshot` ignores the mouse and the front app, so the pictures are
the same on every run. Before and after a refactor:

```sh
swift build && scripts/snapshot-hashes.sh /tmp/before > before.txt
swift build && scripts/snapshot-hashes.sh /tmp/after > after.txt && diff before.txt after.txt
```

Snapshots do not cover timing (hover delays, the six-second toast) or event monitors (outside click,
Escape): check those by hand.
