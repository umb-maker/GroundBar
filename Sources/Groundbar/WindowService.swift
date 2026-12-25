import AppKit
import ApplicationServices
import ScreenCaptureKit

struct AppWindow: Identifiable {
    let id: String
    let title: String
    let frame: CGRect          // global, top-left origin (CG/AX coordinates)
    let scWindow: SCWindow?
    let document: URL?         // file shown in the window (AXDocument), when the app exposes it
    let minimized: Bool
    var element: AXUIElement? = nil  // the window itself: titles and frames change while the list is open

    /// File name for document windows, the window title otherwise.
    var displayName: String { document?.lastPathComponent ?? title }
}

/// Window enumeration (ScreenCaptureKit / Accessibility) and window control (Accessibility).
struct WindowScan: Sendable {
    /// Windows on the Space in view (minimised included): the ones the window list can show.
    let windowCount: Int
    /// Windows on other Spaces: another desktop, or an app in full screen.
    let elsewhere: Int
    let displays: Set<CGDirectDisplayID>
    let documents: [URL]
}

/// Scans apps' windows on a background queue, one scan at a time, and hands the results back on the
/// main thread. Accessibility calls are IPC to other apps: a slow or hung app must never stall the bar.
enum WindowScanner {
    private static let queue = DispatchQueue(label: "app.groundbar.window-scan", qos: .utility)

    /// Apps that don't answer are left out of the results.
    /// Also reads the Dock badges, which change without any notification.
    static func scan(_ pids: [pid_t], completion: @escaping @MainActor ([pid_t: WindowScan], [String: String]) -> Void) {
        queue.async {
            var results: [pid_t: WindowScan] = [:]
            let elsewhere = OtherSpaces.windows()
            for pid in pids {
                if let scan = WindowService.scan(pid: pid, elsewhere: elsewhere[pid] ?? []) { results[pid] = scan }
            }
            let badges = DockBadges.read()
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(results, badges) } }
        }
    }
}

@MainActor
enum WindowService {
    // MARK: Accessibility helpers

    /// Apps already asked to build their accessibility tree (done once per process).
    /// Touched from the background scan and from user actions, so guarded by a lock.
    nonisolated(unsafe) private static var awakened = Set<pid_t>()
    nonisolated private static let awakenedLock = NSLock()

    /// The app's windows, or nil when it doesn't answer (busy, hung or still starting): that is not "none".
    nonisolated static func axWindows(pid: pid_t) -> [AXUIElement]? {
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        var error = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        guard error != .cannotComplete else { return nil }
        let empty = error != .success || (value as? [AXUIElement])?.isEmpty != false
        if empty, awakenedLock.withLock({ awakened.insert(pid).inserted }) {
            // Some apps (e.g. Microsoft Office) only build their accessibility tree once an assistive client asks for it.
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            error = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        }
        guard error != .cannotComplete else { return nil }
        guard error == .success, let windows = value as? [AXUIElement] else { return [] }
        // Real document windows are AXStandardWindow; some apps (Microsoft Word) report minimised
        // documents as AXDialog, so a minimised window always counts.
        var result: [AXUIElement] = [], typed: [AXUIElement] = []
        for window in windows {
            var subrole: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subrole) != .cannotComplete else { return nil }
            if subrole != nil { typed.append(window) }
            if subrole as? String == kAXStandardWindowSubrole || bool(window, kAXMinimizedAttribute) == true { result.append(window) }
        }
        // While an app is hidden all its windows report as AXDialog: count every one, but not Finder's
        // desktop, which has no subrole.
        if result.count < typed.count, bool(app, kAXHiddenAttribute) == true { return typed }
        return result
    }

    /// Window state of one app: how many windows (minimised included), on which displays, showing which files.
    /// Nil when the app doesn't answer.
    /// Runs on `WindowScanner`'s background queue: Accessibility calls wait on the other app.
    nonisolated static func scan(pid: pid_t, elsewhere: [CGRect]) -> WindowScan? {
        guard let windows = axWindows(pid: pid) else { return nil }
        return WindowScan(
            windowCount: windows.count,
            elsewhere: elsewhere.count,
            displays: Set((windows.compactMap { frame($0) } + elsewhere).compactMap(display(containing:))),
            documents: windows.compactMap { string($0, kAXDocumentAttribute).flatMap { URL(string: $0) } }.filter(\.isFileURL))
    }

    /// The display holding the centre of a window frame (global coordinates, top-left origin).
    nonisolated private static func display(containing frame: CGRect) -> CGDirectDisplayID? {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(CGPoint(x: frame.midX, y: frame.midY), 1, &id, &count) == .success, count > 0 else { return nil }
        return id
    }

    nonisolated static func attribute(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success ? value : nil
    }

    nonisolated static func string(_ el: AXUIElement, _ name: String) -> String? { attribute(el, name) as? String }

    nonisolated static func bool(_ el: AXUIElement, _ name: String) -> Bool? { (attribute(el, name) as? NSNumber)?.boolValue }

    nonisolated static func frame(_ el: AXUIElement) -> CGRect? {
        guard let p = attribute(el, kAXPositionAttribute), let s = attribute(el, kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    // MARK: Actions

    /// Brings an app to the front, restoring a minimised window or asking it to reopen one if it has none.
    static func activate(_ app: NSRunningApplication) {
        // Read before showing a hidden app again: for a moment after, its windows can't be told apart.
        let answer = AXIsProcessTrusted() ? axWindows(pid: app.processIdentifier) : []
        if app.isHidden { app.unhide() }
        guard let windows = answer else {
            // Asking a busy app to reopen could make it open a new, empty window.
            setFrontmost(app)
            return
        }
        if windows.isEmpty {
            // Accessibility misses windows on another Space, such as a full-screen one: only an app with none
            // there either is asked to reopen, because that can make it open a new, empty window.
            if OtherSpaces.windows()[app.processIdentifier] != nil { setFrontmost(app) } else { reopen(app) }
            return
        }
        if windows.allSatisfy({ bool($0, kAXMinimizedAttribute) == true }), let first = windows.first {
            AXUIElementSetAttributeValue(first, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            AXUIElementPerformAction(first, kAXRaiseAction as CFString)
        }
        setFrontmost(app)
    }

    static func focus(_ window: AppWindow, of app: NSRunningApplication) {
        if app.isHidden { app.unhide() }
        if let el = window.element {
            AXUIElementSetAttributeValue(el, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(el, kAXRaiseAction as CFString)
        }
        setFrontmost(app)
    }

    static func close(_ window: AppWindow, of app: NSRunningApplication) {
        guard let el = window.element,
              let button = attribute(el, kAXCloseButtonAttribute) else { return }
        AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
    }

    private static func setFrontmost(_ app: NSRunningApplication) {
        let el = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(el, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        app.activate()
    }

    private static func reopen(_ app: NSRunningApplication) {
        guard let url = app.bundleURL else { app.activate(); return }
        TaskbarModel.launch(url)
    }

    // MARK: Enumeration

    /// The app's real windows. Accessibility is the source of truth (it includes minimised windows and the
    /// open document); ScreenCaptureKit windows are matched to them for thumbnails.
    static func windows(of app: NSRunningApplication) async -> [AppWindow] {
        let pid = app.processIdentifier
        let ax = (axWindows(pid: pid) ?? []).map { el in
            (element: el,
             title: string(el, kAXTitleAttribute) ?? "",
             frame: frame(el) ?? .zero,
             document: string(el, kAXDocumentAttribute).flatMap { URL(string: $0) },
             minimized: bool(el, kAXMinimizedAttribute) ?? false)
        }

        var captured: [SCWindow] = []
        if CGPreflightScreenCaptureAccess(),
           let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) {
            captured = content.windows.filter {
                $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width >= 80 && $0.frame.height >= 60
            }
        }

        if ax.isEmpty {
            return captured.compactMap { w in
                guard let title = w.title, !title.isEmpty else { return nil }
                return AppWindow(id: "sc\(w.windowID)", title: title, frame: w.frame, scWindow: w, document: nil, minimized: !w.isOnScreen)
            }
        }

        var unused = captured
        return ax.enumerated().map { i, w in
            let index = unused.firstIndex { $0.title == w.title && abs($0.frame.minX - w.frame.minX) < 4 && abs($0.frame.minY - w.frame.minY) < 4 }
                ?? unused.firstIndex { $0.title == w.title }
            let match = index.map { unused.remove(at: $0) }
            let title = w.title.isEmpty ? (w.document?.lastPathComponent ?? app.localizedName ?? "") : w.title
            return AppWindow(id: match.map { "sc\($0.windowID)" } ?? "ax\(i)", title: title, frame: w.frame,
                             scWindow: match, document: w.document, minimized: w.minimized, element: w.element)
        }
    }


    static func thumbnail(_ window: SCWindow, maxSize: CGSize) async -> NSImage? {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let cfg = SCStreamConfiguration()
        let scale = min(maxSize.width / window.frame.width, maxSize.height / window.frame.height) * 2
        cfg.width = max(1, Int(window.frame.width * scale))
        cfg.height = max(1, Int(window.frame.height * scale))
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}
