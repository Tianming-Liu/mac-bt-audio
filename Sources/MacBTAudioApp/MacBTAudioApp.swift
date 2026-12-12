import AppKit
import Observation
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let reopenNotification = Notification.Name("com.local.mac-bt-audio.app.reopen")

    private let model = MenuModel()
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var panel: ControlPanel?
    private var sampling: Task<Void, Never>?
    private var terminationTimeout: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard claimInstance() else {
            NSApp.terminate(nil)
            return
        }

        model.observeDevices()
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = statusItem
        statusItem.button?.target = self
        statusItem.button?.action = #selector(toggleControls)
        statusItem.button?.toolTip = "MacBTAudio"
        popover.behavior = .transient
        popover.contentViewController = hostControls()
        observeStatusImage()

        sampling = Task { [weak self] in
            var refreshDevices = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                model.sampleStatus()
                refreshDevices.toggle()
                if refreshDevices, popover.isShown || panel?.isVisible == true {
                    model.refreshDevices()
                }
            }
        }

        NSApp.activate(ignoringOtherApps: true)
        // Allow AppKit to place the status item before inspecting its window.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self] in
            self?.showControls()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showControls()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        shutdown()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationTimeout != nil { return .terminateLater }
        guard model.isStarting else { return .terminateNow }
        model.stop()
        // AppKit waits for the reply in its modal run loop.
        let timeout = Timer(timeInterval: 1.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.replyToTermination(sender) }
        }
        terminationTimeout = timeout
        RunLoop.main.add(timeout, forMode: .modalPanel)
        RunLoop.main.add(timeout, forMode: .common)
        Task {
            await model.cancelStartupAndWait()
            replyToTermination(sender)
        }
        return .terminateLater
    }

    private func replyToTermination(_ sender: NSApplication) {
        guard let terminationTimeout else { return }
        self.terminationTimeout = nil
        terminationTimeout.invalidate()
        sender.reply(toApplicationShouldTerminate: true)
    }

    private func claimInstance() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return true }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let currentLaunch = NSRunningApplication.current.launchDate ?? .distantFuture
        let olderInstance = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { app in
                guard !app.isTerminated, app.processIdentifier != currentPID else { return false }
                let launch = app.launchDate ?? .distantFuture
                return launch < currentLaunch || (launch == currentLaunch && app.processIdentifier < currentPID)
            }
        if let olderInstance {
            DistributedNotificationCenter.default().postNotificationName(
                Self.reopenNotification, object: String(olderInstance.processIdentifier),
                userInfo: nil, deliverImmediately: true
            )
            return false
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(reopenFromDuplicate), name: Self.reopenNotification,
            object: String(currentPID), suspensionBehavior: .deliverImmediately
        )
        return true
    }

    @objc private func reopenFromDuplicate() {
        showControls()
    }

    private func observeStatusImage() {
        let state = withObservationTracking {
            model.syncState
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeStatusImage() }
        }
        let description = "MacBTAudio，\(state.title)"
        let image = NSImage(systemSymbolName: state == .syncing ? "hifispeaker.2.fill" : "hifispeaker.2",
                            accessibilityDescription: description)
        image?.isTemplate = true
        statusItem?.button?.image = image
        statusItem?.button?.setAccessibilityLabel(description)
    }

    private func hostControls() -> NSHostingController<MenuPanel> {
        NSHostingController(rootView: MenuPanel(model: model, quit: { NSApp.terminate(nil) }))
    }

    @objc private func toggleControls() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showControls(fromMenuBar: true)
        }
    }

    private func showControls(fromMenuBar: Bool = false) {
        guard statusItem != nil else { return }
        NSApp.activate(ignoringOtherApps: true)
        if popover.isShown {
            if fromMenuBar || NSApp.isActive {
                popover.contentViewController?.view.window?.makeKeyAndOrderFront(nil)
                return
            }
            popover.close()
        }

        model.refreshDevices()
        // A transient popover can close before becoming visible if activation has not completed.
        if (fromMenuBar || NSApp.isActive), let button = visibleStatusButton() {
            panel?.orderOut(nil)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKeyAndOrderFront(nil)
            if popover.isShown { return }
        }
        showFallbackPanel()
    }

    private func visibleStatusButton() -> NSStatusBarButton? {
        guard let statusItem, statusItem.isVisible, let button = statusItem.button,
              !button.isHiddenOrHasHiddenAncestor, let window = button.window,
              window.isVisible, window.alphaValue > 0, window.occlusionState.contains(.visible),
              window.frame.width > 0, window.frame.height > 0,
              let screen = window.screen else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        let menuBarHeight = max(NSStatusBar.system.thickness, screen.frame.maxY - screen.visibleFrame.maxY)
        return StatusItemGeometry.isUnobstructed(frame, on: screen.frame, menuBarHeight: menuBarHeight,
                                                  topRightArea: screen.auxiliaryTopRightArea) ? button : nil
    }

    private func showFallbackPanel() {
        let panel = self.panel ?? makeFallbackPanel()
        if !panel.isVisible, let screen = NSScreen.main {
            panel.setFrameTopLeftPoint(StatusItemGeometry.panelTopLeft(size: panel.frame.size,
                                                                     in: screen.visibleFrame))
        }
        panel.makeKeyAndOrderFront(nil)
    }

    private func makeFallbackPanel() -> ControlPanel {
        let host = hostControls()
        let size = host.view.fittingSize
        let panel = ControlPanel(contentRect: NSRect(origin: .zero, size: size),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        panel.title = "MacBTAudio"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        let material = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        material.material = .hudWindow
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 14
        material.layer?.masksToBounds = true

        let container = NSViewController()
        container.view = material
        container.addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        material.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: material.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: material.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: material.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: material.bottomAnchor),
        ])
        panel.contentViewController = container
        panel.isFloatingPanel = true
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        self.panel = panel
        return panel
    }

    private func shutdown() {
        guard let sampling else { return }
        sampling.cancel()
        self.sampling = nil
        DistributedNotificationCenter.default().removeObserver(self)
        model.shutdown()
    }

}

private final class ControlPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.charactersIgnoringModifiers == "\u{1B}" {
            cancelOperation(nil)
        } else {
            super.sendEvent(event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        close()
    }
}

@main
struct MacBTAudioApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
