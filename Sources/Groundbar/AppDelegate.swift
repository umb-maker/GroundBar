import AppKit
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            Log.write("start: axTrusted=\(AXIsProcessTrusted()) screen=\(CGPreflightScreenCaptureAccess())")
            // Never let a hung app block a scan or the bar for the default 6 s (applies to every element).
            AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
            TaskbarController.shared.start()
            let args = CommandLine.arguments
            if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
                Snapshot.run(to: args[i + 1])
            } else {
                // Permissions are requested from the welcome window, with an explanation, not at launch.
                WelcomeWindow.showIfNeeded()
            }
        }
    }
}
