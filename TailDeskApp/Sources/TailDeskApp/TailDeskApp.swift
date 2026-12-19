import AppKit
import SwiftUI

@main
struct TailDeskApp: App {
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup("TailDesk") {
            MainContentView(state: appState)
                .frame(minWidth: 920, minHeight: 620)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
