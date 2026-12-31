import SwiftUI

@main
struct S3FinderApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("S3Finder") {
            ProfileListView()
                .environment(model)
                .frame(minWidth: 760, minHeight: 480)
                .task { await model.reload() }
        }
        .windowResizability(.contentMinSize)
    }
}
