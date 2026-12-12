import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = MenuModel()
    private var sampling: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.observeDevices()
        sampling = Task { [weak model] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                model?.sampleStatus()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        sampling?.cancel()
        model.stopObservingDevices()
        model.stop()
    }

    func quit() {
        model.stop()
        NSApplication.shared.terminate(nil)
    }
}

@main
struct MacBTAudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuPanel(model: delegate.model, quit: delegate.quit)
        } label: {
            Label("MacBTAudio", systemImage: delegate.model.isRunning ? "waveform" : "hifispeaker.2")
        }
        .menuBarExtraStyle(.window)
    }
}
