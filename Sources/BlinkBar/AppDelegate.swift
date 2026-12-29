import AppKit
import BlinkBarCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = AppModel()
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var lastClosed = ContinuousClock.now - .seconds(1)

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = StatusIcon.make()
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
        statusItem = item

        popover.contentSize = ViewerView.size
        popover.behavior = .transient
        popover.animates = false  // While animating, clicks would be ignored.
        popover.delegate = self
        popover.contentViewController = NSHostingController(
            rootView: ViewerView(model: model, openSettings: { [weak self] in self?.openSettings() })
        )
        NSApp.mainMenu = makeMainMenu()
        observeInterruptions()
        observeEscapeKey()
        model.refreshCameras()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await model.shutDown()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: - Status item

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseDown || event?.modifierFlags.contains(.control) == true {
            showMenu()
        } else if popover.isShown {
            popover.performClose(nil)
        } else if lastClosed.duration(to: .now) > .milliseconds(100), let button = statusItem?.button {
            // Otherwise this very click has just closed the popover.
            model.open()
            NSApp.activate()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func popoverWillClose(_ notification: Notification) {
        lastClosed = .now
        model.close()
    }

    private func showMenu() {
        popover.performClose(nil)
        let menu = NSMenu()
        for camera in model.cameras {
            let item = NSMenuItem(
                title: camera.menuTitle, action: #selector(selectCamera), keyEquivalent: ""
            )
            item.representedObject = camera.id
            item.state = camera.id == model.selectedID ? .on : .off
            item.target = self
            menu.addItem(item)
        }
        if !model.cameras.isEmpty { menu.addItem(.separator()) }
        let settings = NSMenuItem(
            title: "Settings…", action: #selector(openSettings), keyEquivalent: ","
        )
        settings.target = self
        menu.addItem(settings)
        menu.addItem(
            NSMenuItem(
                title: "Quit Blink Bar", action: #selector(NSApplication.terminate), keyEquivalent: "q"
            )
        )
        // A permanently attached menu would also open on a left click.
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    @objc private func selectCamera(_ item: NSMenuItem) {
        if let id = item.representedObject as? Camera.ID { model.select(id) }
    }

    // MARK: - Settings

    @objc private func openSettings() {
        popover.performClose(nil)
        model.refreshCameras()
        if settingsWindow == nil {
            let window = NSWindow(
                contentViewController: NSHostingController(rootView: SettingsView(model: model))
            )
            window.title = "Blink Bar Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// The menu bar is hidden for this app, but its shortcuts (paste!) work.
    private func makeMainMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll), keyEquivalent: "a")
        let app = NSMenu()
        app.addItem(withTitle: "Close", action: #selector(NSWindow.performClose), keyEquivalent: "w")
        app.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        let main = NSMenu()
        for submenu in [app, edit] {
            let item = NSMenuItem()
            item.submenu = submenu
            main.addItem(item)
        }
        return main
    }

    // MARK: - Interruptions

    private func observeEscapeKey() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == 53, popover.isShown else { return event }
            popover.performClose(nil)
            return nil
        }
    }

    /// Nobody is watching when the screen is locked, off or another user's.
    private func observeInterruptions() {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
        ] {
            workspace.addObserver(self, selector: #selector(interrupt), name: name, object: nil)
        }
        workspace.addObserver(
            self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(interrupt), name: .init("com.apple.screenIsLocked"), object: nil
        )
    }

    @objc private func interrupt() {
        popover.close()
    }

    /// macOS waits for this method, which leaves time to end the session.
    @objc private func willSleep() {
        popover.close()
        var isDone = false
        Task {
            await model.shutDown()
            isDone = true
        }
        let deadline = Date.now.addingTimeInterval(3)
        while !isDone, Date.now < deadline {
            RunLoop.main.run(mode: .default, before: .now.addingTimeInterval(0.05))
        }
    }
}
