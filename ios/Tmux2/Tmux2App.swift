import SwiftUI

@main
struct Tmux2App: App {
    @State private var fleet = Fleet()
    @Environment(\.scenePhase) private var phase
    @AppStorage(Typeface.key) private var typeface = Typeface.platformDefault

    init() {
        Typeface.register()
        #if DEBUG && os(macOS)
        // Scripted screenshots launch with `open -g` so the owner's typing
        // never lands in a test window; AppKit then skips the untitled
        // window at launch, so ask SwiftUI's delegate for it, behind.
        if ProcessInfo.processInfo.environment["TMUX2_TEST_BACKGROUND"] != nil {
            NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                   object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    if !NSApp.windows.contains(where: \.isVisible) {
                        _ = NSApp.delegate?.applicationOpenUntitledFile?(NSApp)
                    }
                    for window in NSApp.windows where window.isVisible { window.orderBack(nil) }
                }
            }
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            AgentsView()
                #if DEBUG && os(iOS)
                .modifier(TestCanvas())
                #endif
                .environment(fleet)
                .font(.io(.body))
                // `Font.io` reads the setting once per draw: a new face
                // redraws everything.
                .id(typeface)
                .redrawsOnTextSize()
                #if DEBUG && os(iOS)
                .background { if GeometryProbe.enabled { GeometryProbe().ignoresSafeArea() } }
                #endif
                #if DEBUG
                .task {
                    if let seconds = Double(ProcessInfo.processInfo.environment["TMUX2_TEST_STALL"] ?? "") {
                        try? await Task.sleep(for: .seconds(seconds))
                        SSHLine.stalledBefore = Date()
                        if DaemonClient.tracing { DaemonClient.trace("test: ssh lines stalled") }
                    }
                }
                #endif
                .onChange(of: phase, initial: true) { _, now in
                    #if DEBUG
                    if DaemonClient.tracing { DaemonClient.trace("phase \(now)") }
                    #endif
                    // iOS suspends the app within seconds: drop the sockets
                    // and come back from the cached list on return. A Mac
                    // app keeps its socket.
                    #if os(iOS)
                    if now == .active { fleet.wakeAll() }
                    #else
                    if now == .active { fleet.connectAll() }
                    #endif
                    #if os(iOS)
                    // Kept for the background time iOS grants, so a request
                    // arriving just after still notifies; then dropped.
                    if now == .active { BackgroundLinger.shared.returned() }
                    if now == .background { BackgroundLinger.shared.entered(fleet) }
                    #endif
                }
                #if os(iOS)
                .agentAlerts(fleet)
                .onAppear { AgentAlerts.shared.activate() }
                #endif
                #if DEBUG && os(macOS)
                .onAppear {
                    // Scripted screenshots: one appearance whatever the
                    // system's.
                    switch ProcessInfo.processInfo.environment["TMUX2_TEST_APPEARANCE"] {
                    case "light": NSApp.appearance = NSAppearance(named: .aqua)
                    case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
                    default: break
                    }
                }
                #endif
                #if DEBUG && os(iOS)
                .task {
                    // Scripted checks of the wide layout at launch:
                    // TMUX2_TEST_ROTATE turns the scene (an iPhone's
                    // regular-width split), TMUX2_TEST_WIDE forces regular
                    // traits at the portrait size (the unfolded Duo's look).
                    let env = ProcessInfo.processInfo.environment
                    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                    if env["TMUX2_TEST_ROTATE"] != nil, let scene = scenes.first {
                        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
                    }
                    if env["TMUX2_TEST_WIDE"] != nil {
                        for window in scenes.flatMap(\.windows) {
                            window.traitOverrides.horizontalSizeClass = .regular
                            window.traitOverrides.verticalSizeClass = .regular
                        }
                    }
                }
                #endif
                #if DEBUG
                .task {
                    // Scripted check: the New agent sheet, once a source is up.
                    guard ProcessInfo.processInfo.environment["TMUX2_TEST_NEW"] != nil else { return }
                    try? await Task.sleep(for: .seconds(2))
                    fleet.composingNewAgent = true
                }
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 760)
        // A desktop tool's bar: one short row, not the tall unified one.
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            // The product is still Tmux2 (bundle and menu bar title come from
            // it); what the app says of itself is z3.
            CommandGroup(replacing: .appInfo) {
                Button("About z3") {
                    NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "z3"])
                }
            }
            CommandGroup(replacing: .appVisibility) {
                Button("Hide z3") { NSApp.hide(nil) }.keyboardShortcut("h")
                Button("Hide Others") { NSApp.hideOtherApplications(nil) }.keyboardShortcut("h", modifiers: [.command, .option])
                Button("Show All") { NSApp.unhideAllApplications(nil) }
            }
            CommandGroup(replacing: .appTermination) {
                Button("Quit z3") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
            CommandGroup(replacing: .newItem) {
                Button("New Chat") { fleet.composingNewAgent = true }
                    .keyboardShortcut("n")
                SkipPermissionsToggle()
            }
        }
        #endif
    }
}

#if DEBUG && os(iOS)
/// TMUX2_TEST_SIZE=669x871: lays the app out at another screen's size in
/// points (the unfolded Duo's, 669x871 portrait, 871x669 landscape), scaled
/// down to fit the simulator, so the Duo's split can be looked at without
/// one. Use with TMUX2_TEST_WIDE (the Duo's regular traits).
private struct TestCanvas: ViewModifier {
    private static let size: CGSize? = {
        guard let spec = ProcessInfo.processInfo.environment["TMUX2_TEST_SIZE"] else { return nil }
        let parts = spec.split(separator: "x").compactMap { Double($0) }
        return parts.count == 2 ? CGSize(width: parts[0], height: parts[1]) : nil
    }()

    func body(content: Content) -> some View {
        if let size = Self.size {
            GeometryReader { geo in
                let full = CGSize(width: geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing,
                                  height: geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom)
                let scale = min(full.width / size.width, full.height / size.height)
                content
                    .frame(width: size.width, height: size.height)
                    .scaleEffect(scale)
                    .frame(width: full.width, height: full.height)
                    .border(Color.red, width: 1)
            }
            .ignoresSafeArea()
        } else {
            content
        }
    }
}
#endif
