import AppKit

/// A pop-up button that waits for the app to finish activating before opening its menu.
/// The menu-bar app asks to activate when the popover opens, but macOS completes that only on the first click
/// inside it; a menu opened by that same click closes at once as the activation lands.
final class ActivationPopUpButton: NSPopUpButton {
    /// True once AppKit reports the app active, false after it resigns. Starts false: an accessory app launches inactive.
    @MainActor private(set) static var appActive = false
    @MainActor private static var waiting: (() -> Void)?

    @MainActor static func observeActivation() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                appActive = true
                let open = waiting
                waiting = nil
                open?()
            }
        }
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { appActive = false }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !Self.appActive else { super.mouseDown(with: event); return }
        Self.waiting = { [weak self] in self?.performClick(nil) }
        // If activation never reports (already active, or refused), open the menu anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard Self.waiting != nil else { return }
            Self.waiting = nil
            self?.performClick(nil)
        }
    }
}
