import SwiftUI

// The ssh host list is the phone's; the Mac app talks to its local
// daemon instead.
#if os(iOS)

struct HostsView: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    @State private var hosts: [Host] = []
    @State private var editing: Host?

    var body: some View {
        NavigationStack {
            List {
                Section("Hosts") {
                    ForEach(hosts) { host in
                        Button {
                            editing = host
                        } label: {
                            VStack(alignment: .leading) {
                                Text(host.name).font(.io(.subheadline).weight(.semibold))
                                Text("\(host.user)@\(host.address) · \(host.kind == .agenthub ? "agenthub" : "tmux2 (legacy)")")
                                    .font(.io(.caption)).foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                    .onDelete { hosts.remove(atOffsets: $0) }
                    Button("Add host", systemImage: "plus") { editing = Host() }
                }
                Section {
                    if let line = try? Keys.publicLine() {
                        Text(line).font(.code(.caption2)).textSelection(.enabled)
                        ShareLink(item: line)
                    }
                } header: {
                    Text("This phone's key")
                } footer: {
                    Text("Add it to ~/.ssh/authorized_keys on each host.")
                }
            }
            .navigationTitle("Hosts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done") {
                    fleet.save(hosts)
                    dismiss()
                }
            }
            .sheet(item: $editing) { host in
                HostForm(host: host) { saved in
                    if let at = hosts.firstIndex(where: { $0.id == saved.id }) {
                        hosts[at] = saved
                    } else {
                        hosts.append(saved)
                    }
                }
            }
            .onAppear { hosts = fleet.hosts }
        }
    }
}

private struct HostForm: View {
    @Environment(\.dismiss) private var dismiss
    @State var host: Host
    let onSave: (Host) -> Void

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $host.name)
                TextField("Address", text: $host.address)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Port", value: $host.port, format: .number.grouping(.never))
                    .keyboardType(.numberPad)
                TextField("User", text: $host.user)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Jump host name", text: Binding(
                    get: { host.jump ?? "" },
                    set: { host.jump = $0.isEmpty ? nil : $0 }
                ))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                // tmux2 is gone: the kind only shows for an entry still on it.
                if host.kind == .tmux2 { Picker("Kind", selection: Binding(get: { host.kind }, set: { kind in
                    // A command still at the old kind's default follows the kind.
                    if host.command == host.kind.defaultCommand { host.command = kind.defaultCommand }
                    host.kind = kind
                })) {
                    ForEach(Host.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
                } }
                Section {
                    TextField("Command", text: $host.command, axis: .vertical)
                        .font(.io(.caption))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Command run over ssh")
                } footer: {
                    Text(host.kind == .agenthub
                         ? "agenthub link pipes to the host's daemon and starts it if it is not running."
                         : "The tmux2 JSON line adapter.")
                }
            }
            .navigationTitle(host.name.isEmpty ? "New host" : host.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(host)
                        dismiss()
                    }
                    .disabled(host.name.isEmpty || host.address.isEmpty || host.user.isEmpty)
                }
            }
        }
    }
}
#endif
