import SwiftUI
import UniformTypeIdentifiers

/// Cmd-N: a Claude agent started by the source in a folder, with an
/// optional name, model, permission mode and session to resume.
struct NewAgentSheet: View {
    @Environment(\.dismiss) private var dismiss
    let source: any AgentSource
    /// Called with the id `spawn` answered.
    let started: (String) -> Void

    @AppStorage("newAgentFolder") private var folder = ""
    @State private var name = ""
    @AppStorage("newAgentModel") private var model = ""
    @AppStorage("newAgentMode") private var mode = PermissionMode.standard.rawValue
    @State private var resume = ""
    /// Empty: this machine; else a link's name.
    @State private var node = ""
    @State private var picking = false
    @State private var problem: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                if let daemon = source as? any DaemonSource, !daemon.links.isEmpty {
                    Picker("Machine", selection: $node) {
                        Text(source is LocalDaemon ? "This Mac" : source.name).tag("")
                        ForEach(daemon.links, id: \.name) { link in
                            Text(link.state == "up" ? link.name : "\(link.name) (\(link.state))").tag(link.name)
                        }
                    }
                    if !node.isEmpty, source is LocalDaemon {
                        Text("Type the folder as it is on \(node); the chooser shows this Mac's.")
                            .font(.io(.caption)).foregroundStyle(.secondary)
                    }
                }
                #if os(iOS)
                // A phone cannot browse the host: typed, or a recent folder.
                PhoneFolderField(source: source, node: node, folder: $folder)
                #else
                LabeledContent("Folder") {
                    HStack {
                        Text(folder.isEmpty ? "None" : (folder as NSString).abbreviatingWithTildeInPath)
                            .font(.code(.callout))
                            .lineLimit(1)
                            .truncationMode(.head)
                            .foregroundStyle(folder.isEmpty ? .secondary : .primary)
                        Spacer()
                        Button("Choose…") { picking = true }
                            .disabled(!node.isEmpty)
                    }
                }
                if !node.isEmpty {
                    TextField("Folder on \(node)", text: $folder, prompt: Text("/home/user/project"))
                        .font(.code(.callout))
                }
                #endif
                TextField("Name", text: $name, prompt: Text("Optional"))
                TextField("Model", text: $model, prompt: Text("Default (e.g. opus, sonnet, fable)"))
                    .font(.code(.callout))
                Picker("Permission mode", selection: $mode) {
                    ForEach(PermissionMode.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
                }
                TextField("Resume session", text: $resume, prompt: Text("Optional session uuid"))
                    .font(.code(.callout))
                if let problem {
                    Text(problem).foregroundStyle(.red).font(.io(.footnote))
                }
            }
            .formStyle(.grouped)
            .navigationTitle("New agent")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") { start() }
                        .disabled(folder.isEmpty || busy)
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { folder = url.path(percentEncoded: false) }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 320)
        #endif
    }

    private func start() {
        busy = true
        Task {
            defer { busy = false }
            do {
                let trim = { (text: String) in text.trimmingCharacters(in: .whitespaces) }
                let id = try await source.spawn(SpawnOptions(
                    cwd: folder, name: trim(name), model: trim(model),
                    permissionMode: mode == PermissionMode.standard.rawValue ? "" : mode, resume: trim(resume),
                    node: node))
                started(id)
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
