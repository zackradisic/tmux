import SwiftUI

@main
struct Tmux2App: App {
    @State private var fleet = Fleet()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            AgentsView()
                .environment(fleet)
                .fontDesign(.monospaced)
                .onChange(of: phase, initial: true) { _, now in
                    // iOS suspends the app within seconds: drop the sockets
                    // and come back from the cached list on return.
                    if now == .active { fleet.connectAll() }
                    if now == .background { fleet.disconnectAll() }
                }
        }
    }
}
