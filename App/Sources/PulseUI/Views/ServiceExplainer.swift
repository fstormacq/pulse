import AppKit
import ProductIdentity
import SwiftUI

/// What Pulse says before it asks macOS to approve its service: why, what is
/// installed, what macOS shows next, and how to remove it. Nothing is asked of
/// macOS until Continue.
public struct ServiceExplainerView: View {
    let explainer: ServiceExplainer
    let onContinue: () -> Void
    let onCancel: () -> Void

    public init(explainer: ServiceExplainer, onContinue: @escaping () -> Void = {}, onCancel: @escaping () -> Void = {}) {
        self.explainer = explainer
        self.onContinue = onContinue
        self.onCancel = onCancel
    }

    private var title: String {
        switch explainer {
        case .install: "Install Fan Control"
        case .migrate: "Move Fan Control into Pulse"
        case .reapprove: "Approve Fan Control Again"
        }
    }

    private var subtitle: String {
        switch explainer {
        case .install:
            "Pulse needs your approval once to set fan speeds."
        case .migrate:
            "Pulse no longer installs its service with an administrator script. Approve it once in System Settings, and updates won't ask again."
        case .reapprove:
            "macOS stopped running Pulse's service. Approve it again to restart fan control."
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 14) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.title3.weight(.semibold))
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 14) {
                ExplainerRow(systemImage: "lock.shield", title: "Why it needs approval") {
                    Text("Only the system can change fan speeds. A small service inside Pulse does it for the app, so Pulse itself never runs with special rights.")
                }
                ExplainerRow(systemImage: "fanblades", title: "What it does") {
                    Text("It reads the temperature sensors and sets the fan speeds, nothing else. It collects no data and changes no other setting; it only checks GitHub once a day for a new version. By default, macOS takes the fans back when Pulse quits.")
                    if let url = URL(string: "https://github.com/fstormacq/pulse") {
                        Link("Source code on GitHub", destination: url).foregroundStyle(Color(nsColor: .linkColor))
                    }
                }
                ExplainerRow(systemImage: "checklist", title: "What happens next") {
                    Text("1. macOS shows a notification, “App Background Activity”.")
                    Text("2. System Settings opens at Login Items. Turn on Pulse, then confirm with Touch ID or your password.")
                }
                if explainer == .migrate {
                    ExplainerRow(systemImage: "arrow.triangle.swap", title: "Your settings stay") {
                        Text("The previous service is removed on its own once the new one starts. Your curves and settings are kept.")
                    }
                }
                ExplainerRow(systemImage: "trash", title: "How to remove it") {
                    Text("Choose Uninstall in Pulse › Settings › Service, or move Pulse to the Trash. Either way, macOS takes the fans back.")
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Continue", action: onContinue)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}

private struct ExplainerRow<Content: View>: View {
    let systemImage: String
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: systemImage)
                .font(.body)
                .foregroundStyle(.tint)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.semibold))
                content
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The explanation, as a sheet on the Settings window opened at Service, like
/// the stress test on the Curves pane. A small window of its own when no window
/// can take it (another sheet is open there). Built when shown, released when
/// closed.
@MainActor
public final class ServiceExplainerWindowController: NSObject, NSWindowDelegate {
    private let setup: ServiceSetup
    /// The window the sheet attaches to, brought to the front; nil for none.
    private let host: @MainActor () -> NSWindow?
    private var window: NSWindow?
    /// The window `window` is a sheet on, when it is one.
    private weak var sheetParent: NSWindow?

    public init(setup: ServiceSetup, host: @escaping @MainActor () -> NSWindow? = { nil }) {
        self.setup = setup
        self.host = host
    }

    public func show(_ explainer: ServiceExplainer) {
        let view = ServiceExplainerView(
            explainer: explainer,
            onContinue: { [weak self] in
                guard let self else { return }
                self.close()
                Task { await self.setup.confirm(explainer) }
            },
            onCancel: { [weak self] in self?.close() }
        )
        if let window {
            // Already showing: only the text changes.
            window.contentViewController = NSHostingController(rootView: view)
            NSApp.activate()
            (sheetParent ?? window).makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentViewController = NSHostingController(rootView: view)
        window.isReleasedWhenClosed = false
        self.window = window
        NSApp.activate()
        if let parent = host(), parent.attachedSheet == nil {
            sheetParent = parent
            parent.beginSheet(window) { [weak self] _ in self?.released(window) }
        } else {
            window.title = ""
            window.titlebarAppearsTransparent = true
            window.delegate = self
            window.center()
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func close() {
        guard let window else { return }
        if let sheetParent { sheetParent.endSheet(window) } else { window.close() }
    }

    public func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        released(closing)
    }

    private func released(_ closing: NSWindow) {
        DispatchQueue.main.async { [weak self] in
            closing.contentViewController = nil
            if self?.window === closing {
                self?.window = nil
                self?.sheetParent = nil
            }
        }
    }
}
