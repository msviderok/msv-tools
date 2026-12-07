import SwiftUI

@main
struct TVTrackpadApp: App {
    @State private var appState = AppState()

    var body: some Scene {
        MenuBarExtra {
            PopoverView(state: appState)
        } label: {
            Image(systemName: appState.connectedClients > 0 ? "hand.tap.fill" : "hand.tap")
        }
        .menuBarExtraStyle(.window)
    }
}
