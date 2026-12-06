import AppKit
import SwiftUI

@main
struct PomoTideApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        // The menu bar item and popover are AppKit, see StatusItemController.
        // A scene is still required; this one never shows.
        SwiftUI.Settings { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: StatusItemController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = StatusItemController(timer: PomodoroTimer(settings: Settings()))
    }
}

/// Menu bar item with the popover.
///
/// AppKit instead of SwiftUI's `MenuBarExtra`, because only `NSPopover` can be opened from code,
/// e.g. when the next phase waits to be started.
@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate {
    private let timer: PomodoroTimer
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let navigation = PopoverNavigation()
    /// Watches clicks in other apps while the popover is shown.
    private var outsideClickMonitor: Any?

    init(timer: PomodoroTimer) {
        self.timer = timer
        super.init()
        let content = NSHostingController(rootView: PopoverView()
            .environment(timer)
            .environment(timer.settings)
            .environment(navigation))
        // Follow the content's size when switching between timer and settings.
        content.sizingOptions = .preferredContentSize
        popover.contentViewController = content
        // Not .transient: its own click tracking closed the gear menu right after it opened,
        // and stopped closing the popover after that. Outside clicks are handled below.
        popover.behavior = .applicationDefined
        popover.delegate = self
        if let button = item.button {
            button.target = self
            button.action = #selector(buttonClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        timer.onWaiting = { [weak self] in self?.show() }
        updateLabel()
    }

    @objc private func buttonClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showMenu()
        } else {
            popover.isShown ? popover.performClose(nil) : show()
        }
    }

    /// Right-click menu with Settings, About and Quit.
    private func showMenu() {
        popover.performClose(nil)
        let menu = NSMenu()
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: "").target = self
        menu.addItem(withTitle: "About PomoTide", action: #selector(showAbout), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Quit PomoTide", action: #selector(quit), keyEquivalent: "").target = self
        // Attaching the menu makes the status item show it like a regular menu bar menu;
        // detach it again so left clicks keep opening the popover.
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func openSettings() {
        navigation.showSettings = true
        show()
    }

    @objc private func showAbout() { AppActions.showAbout() }
    @objc private func quit() { AppActions.quit() }

    func show() {
        guard !popover.isShown, let button = item.button else { return }
        // Activate first, so text fields in the popover can take the keyboard focus.
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if let window = popover.contentViewController?.view.window {
            window.makeKey()
            // AppKit focuses the first control, which drew a focus ring around the gear.
            // Start without a focused control; Tab still moves the focus as usual.
            window.makeFirstResponder(nil)
        }
        Task { await timer.focus.refresh() }
    }

    // Close on clicks in other apps and when PomoTide loses the focus, as a transient popover
    // would. Mouse monitors need no Accessibility permission.

    func popoverDidShow(_ notification: Notification) {
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.popover.performClose(nil) }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(appResigned),
                                               name: NSApplication.didResignActiveNotification, object: nil)
    }

    func popoverDidClose(_ notification: Notification) {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
        NotificationCenter.default.removeObserver(self, name: NSApplication.didResignActiveNotification, object: nil)
    }

    @objc private func appResigned() {
        popover.performClose(nil)
    }

    /// Redraws the menu bar image whenever a value it reads changes.
    private func updateLabel() {
        withObservationTracking {
            let image = MenuBarLabel.image(for: timer)
            item.button?.image = image
            item.button?.setAccessibilityLabel(image.accessibilityDescription ?? "PomoTide")
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateLabel() }
        }
    }
}

enum MenuBarLabel {
    @MainActor
    static func image(for timer: PomodoroTimer) -> NSImage {
        // nil: the app's own ring and wave, before the start and during focus.
        let symbol: String? = switch (timer.phase, timer.isPaused) {
        case (.idle, _): nil
        case (_, true): "pause.circle"
        case (.focus, _): nil
        default: "figure.mind.and.body"
        }
        if timer.phase != .idle, timer.settings.showTimeInMenuBar {
            return pill(icon: icon(symbol, size: 13), text: timer.remainingText)
        }
        let image = icon(symbol, size: 16)
        image.accessibilityDescription = "PomoTide"
        return image
    }

    private static func icon(_ symbol: String?, size: CGFloat) -> NSImage {
        guard let symbol,
              let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(
                  // Same sizes and weights the symbols had before: 13 pt regular alone, 12 pt medium in the pill.
                  size > 14 ? NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
                      : NSImage.SymbolConfiguration(pointSize: 12, weight: .medium, scale: .medium))
        else { return MenuBarIcon.image(size: size) }
        image.isTemplate = true
        return image
    }

    /// Icon and remaining time on a soft rounded background.
    ///
    /// Drawn as a template image: only alpha counts, and macOS tints it to match the menu bar.
    /// The background is drawn at low alpha, icon and text at full alpha.
    static func pill(icon: NSImage, text: String) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let label = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.black])
        let iconSize = icon.size
        let textSize = label.size()
        let padding: CGFloat = 6, gap: CGFloat = 4, height: CGFloat = 18
        let width = ceil(padding + iconSize.width + gap + textSize.width + padding)

        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            NSColor.black.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
            icon.draw(in: NSRect(x: padding, y: (height - iconSize.height) / 2,
                                 width: iconSize.width, height: iconSize.height))
            label.draw(at: NSPoint(x: padding + iconSize.width + gap, y: (height - textSize.height) / 2))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = text
        return image
    }
}
