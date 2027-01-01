import SwiftUI

@main
struct S3FinderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()
    @State private var launchAtLogin = LaunchAtLoginController()
    @State private var activity = ActivityMonitor()

    var body: some Scene {
        Window("S3Finder", id: "main") {
            ProfileListView()
                .environment(model)
                .environment(launchAtLogin)
                .environment(activity)
                .frame(minWidth: 780, minHeight: 500)
                .task {
                    await model.reload()
                    activity.refresh()
                }
        }
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            MenuBarView()
                .environment(model)
                .environment(launchAtLogin)
                .environment(activity)
                .task {
                    await model.reload()
                    activity.refresh()
                }
        } label: {
            MenuBarLabel(state: menuBarIconState)
                .environment(model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(model)
                .environment(launchAtLogin)
        }
    }

    private var menuBarIconState: MenuBarIconState {
        if activity.hasActiveTransfers {
            return .transferring
        }
        if activity.unseenErrorCount > 0 {
            return .error
        }
        return .idle
    }
}

private enum MenuBarIconState {
    case idle
    case transferring
    case error
}

private struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let state: MenuBarIconState

    var body: some View {
        Group {
            switch state {
            case .idle:
                Image("menubar-icon")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
            case .transferring:
                Image(systemName: "arrow.up.arrow.down.circle.fill")
            case .error:
                Image(systemName: "exclamationmark.triangle.fill")
            }
        }
        .accessibilityLabel("S3Finder")
        .onAppear {
            if let delegate = NSApp.delegate as? AppDelegate {
                delegate.openMainWindowHandler = { openWindow(id: "main") }
                delegate.openURLHandler = { url in model.handleIncomingURL(url) }
            }
        }
    }
}
