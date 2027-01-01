import AppKit
import Foundation

/// Keeps S3Finder alive in the Menu Bar after closing the main window and manages Dock visibility.
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let hideDockDefaultsKey = "S3Finder.hideDockWhenClosed"

    /// Registered by SwiftUI scenes so Dock/Spotlight reopens can restore the single `"main"` window.
    var openMainWindowHandler: (() -> Void)? {
        didSet { flushPendingURLIfReady() }
    }
    /// Registered by `S3FinderApp` so `s3finder://` URLs work even when the main window is closed or on cold launch.
    var openURLHandler: ((URL) -> Void)? {
        didSet { flushPendingURLIfReady() }
    }

    private var pendingURL: URL?
    private nonisolated(unsafe) var windowCloseObserver: NSObjectProtocol?
    private nonisolated(unsafe) var windowBecomeKeyObserver: NSObjectProtocol?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if let openURLHandler {
            openMainWindowHandler?()
            openURLHandler(url)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            pendingURL = url
        }
    }

    private func flushPendingURLIfReady() {
        guard let url = pendingURL, let openURLHandler else { return }
        pendingURL = nil
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        openMainWindowHandler?()
        openURLHandler(url)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if !flag {
            openMainWindowHandler?()
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if UserDefaults.standard.object(forKey: Self.hideDockDefaultsKey) == nil {
            UserDefaults.standard.set(true, forKey: Self.hideDockDefaultsKey)
        }

        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let closingWindow = notification.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self, let closingWindow, Self.isRegularAppWindow(closingWindow) else { return }
                self.scheduleSyncActivationPolicy(excluding: closingWindow)
            }
        }

        windowBecomeKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let window = notification.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self, let window, Self.isRegularAppWindow(window) else { return }
                self.syncActivationPolicy(excluding: nil)
            }
        }

        // Wait briefly for SwiftUI to present its initial Window (if not suppressed/closed)
        // before deciding whether to switch to `.accessory`.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            self?.syncActivationPolicy(excluding: nil)
        }
    }

    deinit {
        if let windowCloseObserver { NotificationCenter.default.removeObserver(windowCloseObserver) }
        if let windowBecomeKeyObserver { NotificationCenter.default.removeObserver(windowBecomeKeyObserver) }
    }

    private func scheduleSyncActivationPolicy(excluding closingWindow: NSWindow?) {
        Task { @MainActor in
            // Wait one runloop tick so the window's visibility state settles.
            self.syncActivationPolicy(excluding: closingWindow)
        }
    }

    func syncActivationPolicy(excluding closingWindow: NSWindow? = nil) {
        let hideWhenClosed = UserDefaults.standard.bool(forKey: Self.hideDockDefaultsKey)
        guard hideWhenClosed else {
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            return
        }

        let hasActiveWindow = NSApp.windows.contains { window in
            window !== closingWindow
                && (window.isVisible || window.isMiniaturized)
                && Self.isRegularAppWindow(window)
        }
        let desired: NSApplication.ActivationPolicy = hasActiveWindow ? .regular : .accessory
        if NSApp.activationPolicy() != desired {
            NSApp.setActivationPolicy(desired)
        }
    }

    private static func isRegularAppWindow(_ window: NSWindow) -> Bool {
        // Ignore MenuBarExtra popover panels, status bar windows, and transient utility panels.
        if window is NSPanel { return false }
        let className = NSStringFromClass(type(of: window))
        if className.contains("MenuBarExtra") || className.contains("NSStatusBar") { return false }
        return window.styleMask.contains(.titled)
    }
}
