#if DEBUG && os(iOS)
import SwiftUI
import UIKit

/// Every debug build (TMUX2_GEOMETRY=0 turns it off): logs the SDK the app
/// was built with, the screen, scene, window and safe-area geometry, size
/// classes and orientation to Documents/geometry.log each time they change
/// (fold, rotation), to tell whether a strip of the screen (the unfolded
/// Duo's status-bar strip on the right in landscape) is inside the app's
/// window and so drawable, or outside it and the system's. iPhone Duo
/// gives an app built with the iOS 27.0 SDK a window that stops short of
/// the status bar on the right edge; only the 27.1 SDK goes edge to edge
/// (developer.apple.com/iphone-duo/prepare). Pull it with
/// `xcrun devicectl device copy from --device <udid> --domain-type
/// appDataContainer --domain-identifier <bundle id> --source
/// Documents/geometry.log --destination <file>`.
struct GeometryProbe: UIViewRepresentable {
    static var enabled: Bool { ProcessInfo.processInfo.environment["TMUX2_GEOMETRY"] != "0" }
    /// The SDK and Xcode this binary was built with (Info.plist).
    static let built: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        return "sdk=\(info["DTSDKName"] as? String ?? "?") xcode=\(info["DTXcode"] as? String ?? "?") "
            + "xcodeBuild=\(info["DTXcodeBuild"] as? String ?? "?") ios=\(UIDevice.current.systemVersion)"
    }()
    static let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("geometry.log")

    static func write(_ line: String) {
        let stamped = Date().formatted(.iso8601) + " " + line + "\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(Data(stamped.utf8)); try? handle.close()
        } else {
            try? Data(stamped.utf8).write(to: url)
        }
    }

    func makeUIView(context: Context) -> ProbeView { ProbeView() }
    func updateUIView(_ view: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        private var last = ""

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            registerForTraitChanges([UITraitHorizontalSizeClass.self, UITraitVerticalSizeClass.self]) { (view: ProbeView, _: UITraitCollection) in
                view.report()
            }
        }
        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() { super.didMoveToWindow(); report() }
        override func layoutSubviews() { super.layoutSubviews(); report() }
        override func safeAreaInsetsDidChange() { super.safeAreaInsetsDidChange(); report() }

        private func report() {
            guard let window, let scene = window.windowScene else { return }
            let screen = scene.screen
            func r(_ rect: CGRect) -> String { "\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))" }
            func i(_ e: UIEdgeInsets) -> String { "t\(Int(e.top)) l\(Int(e.left)) b\(Int(e.bottom)) r\(Int(e.right))" }
            let orientation = ["unknown", "portrait", "upsideDown", "landscapeLeft", "landscapeRight"][min(scene.effectiveGeometry.interfaceOrientation.rawValue, 4)]
            let traits = scene.traitCollection
            let line = "geometry \(GeometryProbe.built)"
                + " screen=\(r(screen.bounds)) native=\(r(screen.nativeBounds)) scale=\(screen.scale)"
                + " scene=\(r(scene.coordinateSpace.bounds)) sceneGeometry=\(r(scene.effectiveGeometry.coordinateSpace.bounds))"
                + " window=\(r(window.frame)) inScreen=\(r(window.convert(window.bounds, to: screen.coordinateSpace)))"
                + " windowSafe=\(i(window.safeAreaInsets)) rootSafe=\(i(safeAreaInsets)) orientation=\(orientation)"
                + " hsize=\(traits.horizontalSizeClass == .regular ? "regular" : "compact")"
                + " vsize=\(traits.verticalSizeClass == .regular ? "regular" : "compact")"
                + " statusBar=\(scene.statusBarManager.map { r($0.statusBarFrame) + ($0.isStatusBarHidden ? " hidden" : "") } ?? "?")"
                + " scenes=\(UIApplication.shared.connectedScenes.count) device=\(UIDevice.current.model)"
            guard line != last else { return }
            last = line
            GeometryProbe.write(line)
        }
    }
}
#endif
