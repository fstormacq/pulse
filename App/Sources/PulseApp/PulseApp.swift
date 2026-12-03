import AppKit
import PulseUI
import SwiftUI

@main
struct PulseApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // The menu bar item and windows are AppKit-managed (see StatusItemController).
        Settings { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = PulseStore.live()
    private var explainer: ServiceExplainerWindowController?
    private var statusItem: StatusItemController?
    private var settings: SettingsWindowController?
    private var safetyNotifier: SafetyNotifier?
    private var automation: AutomationController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let automation = AutomationController(store: store)
        self.automation = automation
        let settings = SettingsWindowController(store: store, automation: automation)
        self.settings = settings
        statusItem = StatusItemController(store: store) { settings.show($0) }
        let explainer = ServiceExplainerWindowController(setup: store.serviceSetup) { settings.windowForSheet(at: .pane(.service)) }
        self.explainer = explainer
        store.serviceSetup.presentExplainer = { explainer.show($0) }
        safetyNotifier = SafetyNotifier(store: store)
        store.start()
    }

    /// Unsaved curve edits get a chance to be saved before quitting; then the
    /// store hands the fans back to macOS (unless curves keep running).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let settings else { return .terminateNow }
        var cancelledAtOnce = false
        var asked = false
        let store = self.store
        settings.confirmTermination { quit in
            guard quit else {
                if asked { sender.reply(toApplicationShouldTerminate: false) } else { cancelledAtOnce = true }
                return
            }
            // Always after this method returns .terminateLater: a Task runs later.
            Task { @MainActor in
                await store.prepareForQuit()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        asked = true
        return cancelledAtOnce ? .terminateCancel : .terminateLater
    }
}
