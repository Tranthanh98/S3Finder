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
            MenuBarLabel(symbolName: menuBarSymbolName)
                .environment(model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(model)
                .environment(launchAtLogin)
        }
    }

    private var menuBarSymbolName: String {
        if activity.hasActiveTransfers {
            return "arrow.up.arrow.down.circle.fill"
        }
        if activity.unseenErrorCount > 0 {
            return "externaldrive.badge.exclamationmark"
        }
        return model.mountedIDs.isEmpty ? "externaldrive" : "externaldrive.fill"
    }
}

private struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let symbolName: String

    var body: some View {
        Image(systemName: symbolName)
            .accessibilityLabel("S3Finder")
            .onAppear {
                if let delegate = NSApp.delegate as? AppDelegate {
                    delegate.openMainWindowHandler = { openWindow(id: "main") }
                    delegate.openURLHandler = { url in model.handleIncomingURL(url) }
                }
            }
    }
}
