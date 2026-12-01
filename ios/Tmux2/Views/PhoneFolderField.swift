#if os(iOS)
import SwiftUI

/// The New agent sheet's folder on a phone, which cannot browse the host:
/// typed, or picked from the folders agents ran in on the chosen machine
/// (this daemon's own rows, or a linked node's), most recent first.
struct PhoneFolderField: View {
    let source: any AgentSource
    /// Empty: the daemon's own machine; else a link's name.
    let node: String
    @Binding var folder: String

    private var recent: [String] {
        var seen = Set<String>()
        return source.agents
            .filter { ($0.link ?? "") == node }
            .sorted { ($0.last_active_ms ?? 0) > ($1.last_active_ms ?? 0) }
            .compactMap(\.cwd)
            .filter { seen.insert($0).inserted }
            .prefix(12)
            .map { $0 }
    }

    var body: some View {
        Section {
            TextField("Folder", text: $folder, prompt: Text(node.isEmpty ? "~/Code/project" : "/home/user/project"))
                .font(.code(.callout))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !recent.isEmpty {
                Menu {
                    ForEach(recent, id: \.self) { path in
                        Button(Self.short(path)) { folder = path }
                    }
                } label: {
                    Label("Recent folders", systemImage: "clock.arrow.circlepath")
                }
            }
        } header: {
            Text("Folder on \(node.isEmpty ? source.name : node)")
        } footer: {
            Text("Typed as it is on that machine; ~ is its home.")
        }
    }

    /// `/Users/x/Code/tab` as `~/Code/tab` when it is under a home.
    static func short(_ path: String) -> String {
        for prefix in ["/Users/", "/home/"] where path.hasPrefix(prefix) {
            let rest = path.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/") { return "~" + rest[slash...] }
            return "~"
        }
        return path
    }
}
#endif
