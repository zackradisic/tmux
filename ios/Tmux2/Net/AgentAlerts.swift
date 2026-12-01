#if os(iOS)
import SwiftUI
import UIKit
import UserNotifications

/// Push-style awareness without a push server: while the app is in front,
/// or for the half minute iOS gives it after it leaves, a local notification
/// when an agent starts waiting on the user (enters `needs_input`) or gains
/// a `request`. Tapping it opens that agent.
///
/// Real pushes while the app is suspended need APNs, which needs a relay
/// that holds the device token and hears the daemon's events: not built.
@MainActor @Observable
final class AgentAlerts: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AgentAlerts()

    /// The agent (`Agent.key`) a tapped notification asks to open; the list
    /// opens it once its row is there and clears this.
    var opening: String?

    /// What each agent last waited on: its request id, or `needs_input` and
    /// when it began. Agents seen for the first time are only recorded.
    @ObservationIgnored private var seen: [String: String] = [:]
    @ObservationIgnored private var asked = false

    func activate() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        guard !asked else { return }
        asked = true
        #if DEBUG
        // Simulator runs: no permission prompt over the screenshots.
        if ProcessInfo.processInfo.environment["TMUX2_TEST_NO_NOTIFY"] != nil { return }
        #endif
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    static func waitingOn(_ agent: Agent) -> String? {
        if agent.isEnded || agent.isArchived { return nil }
        if let request = agent.request { return "request:\(request.id)" }
        if agent.status == "needs_input" { return "input:\(agent.waiting_ms ?? 0)" }
        return nil
    }

    /// The rows as they are now, from sources that are online (a cached
    /// list read at launch is not news).
    func observe(_ agents: [Agent]) {
        for agent in agents {
            let now = Self.waitingOn(agent)
            let known = seen.keys.contains(agent.key)
            let before = seen[agent.key] ?? nil
            seen[agent.key] = now
            guard known, let now, now != before else { continue }
            post(agent)
        }
    }

    private func post(_ agent: Agent) {
        #if DEBUG
        print("AgentAlerts: notify \(agent.key.replacingOccurrences(of: "\t", with: " ")) \(Self.waitingOn(agent) ?? "")")
        #endif
        let content = UNMutableNotificationContent()
        content.title = agent.title
        if let request = agent.request {
            content.body = [request.label, request.summary ?? request.questions.first?.question]
                .compactMap { $0 }.joined(separator: " ")
        } else {
            content.body = agent.waiting_for.map { "Waiting: \($0)" } ?? "Waiting for you"
        }
        content.subtitle = agent.link ?? agent.host
        content.sound = .default
        content.threadIdentifier = agent.key
        content.userInfo = ["key": agent.key]
        let request = UNNotificationRequest(identifier: agent.key, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        let key = response.notification.request.content.userInfo["key"] as? String
        Task { @MainActor in
            AgentAlerts.shared.opening = key
            done()
        }
    }
}

/// iOS stops the app a few seconds after it leaves the screen. The links
/// are kept for the background time it grants (about 30 s) so a request
/// that arrives right after still notifies, then dropped as before.
@MainActor
final class BackgroundLinger {
    static let shared = BackgroundLinger()
    private var task: UIBackgroundTaskIdentifier = .invalid
    private var timer: Task<Void, Never>?

    func entered(_ fleet: Fleet) {
        guard task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: "z3 links") { [weak self] in
            MainActor.assumeIsolated { self?.end(fleet) }
        }
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(25))
            if !Task.isCancelled { self?.end(fleet) }
        }
    }

    func returned() {
        timer?.cancel()
        timer = nil
        if task != .invalid {
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
    }

    private func end(_ fleet: Fleet) {
        fleet.disconnectAll()
        returned()
    }
}

extension View {
    /// Feed the alerts with the rows of the sources that are online.
    func agentAlerts(_ fleet: Fleet) -> some View {
        onChange(of: fleet.sources.filter { $0.state == .online }.flatMap(\.agents).map { "\($0.key)|\(AgentAlerts.waitingOn($0) ?? "")" }) {
            AgentAlerts.shared.observe(fleet.sources.filter { $0.state == .online }.flatMap(\.agents))
        }
    }
}
#endif
