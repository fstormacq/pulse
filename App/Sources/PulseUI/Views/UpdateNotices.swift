import AppKit
import ProductIdentity
import SwiftUI

/// The popover's notices about installing and approving the fan control service.
struct ServiceNotices: View {
    let setup: ServiceSetup

    var body: some View {
        switch setup.status {
        case .notInstalled:
            Notice(systemImage: "lock.shield", tint: .blue, title: "Fan control is not installed",
                   message: "Temperatures are read-only until you install the Pulse service. It takes one approval in System Settings.",
                   actionTitle: "Install…", action: { setup.begin(.install) })
        case .unavailable:
            Notice(systemImage: "lock.shield", tint: .orange, title: "Fan control is not installed",
                   message: "This copy of Pulse can't install its service. Install Pulse from its GitHub releases or with Homebrew.")
        case .awaitingApproval:
            Notice(systemImage: "hand.raised", tint: .blue, title: "Waiting for your approval",
                   message: "In System Settings › Login Items, turn on Pulse to start fan control.",
                   actionTitle: "Open System Settings", action: { setup.openLoginItems() },
                   secondaryTitle: "Learn More…", secondaryAction: { setup.begin(.install) })
        case .starting:
            Notice(systemImage: "hourglass", tint: .blue, title: "Starting fan control…",
                   message: "macOS is starting the Pulse service.")
        case .notResponding:
            Notice(systemImage: "exclamationmark.triangle", tint: .orange, title: "Fan control isn't responding",
                   message: "macOS no longer runs the Pulse service. Approving it again restarts it; macOS has the fans meanwhile.",
                   actionTitle: "Approve Again…", action: { setup.begin(.reapprove) })
        case .running(_, .classic) where setup.suggestedExplainer == .migrate:
            Notice(systemImage: "arrow.triangle.swap", tint: .blue, title: "Move fan control into Pulse",
                   message: "Your fan service was installed by an administrator script. One approval in System Settings moves it into Pulse, and updates won't ask again.",
                   actionTitle: "Continue…", action: { setup.begin(.migrate) })
        case .checking, .running:
            EmptyView()
        }
        if let error = setup.error {
            Notice(systemImage: "xmark.octagon", tint: .red, title: "Fan control", message: error,
                   actionTitle: "Dismiss", action: { setup.error = nil })
        }
    }
}

/// The popover's notices about the fan control service's version and new releases.
struct UpdateNotices: View {
    let updates: UpdateCenter

    var body: some View {
        switch updates.service {
        case .current:
            EmptyView()
        case .updating(let installed, let available):
            Notice(
                systemImage: "arrow.triangle.2.circlepath",
                tint: .blue,
                title: "Updating the fan control service",
                message: "Restarting it with this version of Pulse (\(installed) → \(available)). macOS has the fans for a few seconds."
            )
        case .outdated(let installed, let available, let error):
            Notice(
                systemImage: "arrow.triangle.2.circlepath",
                tint: .orange,
                title: "The fan control service is out of date",
                message: "It still runs \(installed), and Pulse is \(available). " + (error ?? "Restarting it takes a few seconds."),
                actionTitle: "Restart Service",
                action: { updates.updateService() }
            )
        }
        if let version = updates.availableVersion {
            Notice(
                systemImage: "arrow.down.circle",
                tint: .blue,
                title: "Pulse \(version) is available",
                message: updates.channel.upgradeCommand.map { "Upgrade in Terminal: \($0)" }
                    ?? "Download it from GitHub and replace Pulse in Applications.",
                actionTitle: updates.channel.upgradeCommand == nil ? "Download…" : "Copy Command",
                action: { Self.upgrade(with: updates.channel.upgradeCommand) },
                secondaryTitle: "Later",
                secondaryAction: { updates.dismissAvailableVersion() }
            )
        }
    }

    private static func upgrade(with command: String?) {
        if let command {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        } else if let url = URL(string: ProductIdentity.releasesURL) {
            NSWorkspace.shared.open(url)
        }
    }
}
