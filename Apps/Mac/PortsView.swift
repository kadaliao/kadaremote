import KadaClientKit
import KadaCore
import SwiftUI

/// Which ports of a computer appear under `localhost` on this Mac.
struct PortsView: View {
    let mapper: PortMapper
    let name: String
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var showsOthers = false

    var body: some View {
        let entries = mapper.entries, shown = entries.filter { isMain($0) }, others = entries.filter { !isMain($0) }
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle(isOn: Binding(get: { mapper.choices.automatic }, set: mapper.setAutomatic)) {
                        Text("自动映射正在运行的开发服务")
                        Text("“\(name)”上的服务一启动，这台 Mac 的 localhost 就能打开它，停了就撤掉。关掉窗口、重新打开 KadaRemote 以后仍然有效。")
                    }
                    .toggleStyle(.switch)
                } footer: { status }
                if mapper.state == .open || !shown.isEmpty {
                    Section("端口") {
                        ForEach(shown) { PortRow(entry: $0, mapper: mapper) }
                        if shown.isEmpty { Text("“\(name)”上没有正在运行的开发服务。").foregroundStyle(.secondary) }
                        HStack {
                            TextField("端口号", text: $text, prompt: Text("映射别的端口，例如 5432")).labelsHidden().onSubmit(add)
                            Button("映射", action: add).disabled(typed == nil)
                        }
                    }
                }
                if !others.isEmpty {
                    Section(isExpanded: $showsOthers) { ForEach(others) { PortRow(entry: $0, mapper: mapper) } } header: { Text("系统、后台服务和其他 App（\(others.count)）") }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Text("只有这台 Mac 自己能打开映射过来的端口。").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 600, height: 520)
        .onAppear { mapper.isWatched = true }
        .onDisappear { mapper.isWatched = false }
    }

    private func isMain(_ e: PortMapper.Entry) -> Bool { e.isWanted || e.listening?.usual == true }

    private var typed: Int? { Int(text.trimmingCharacters(in: .whitespaces)).flatMap { (1...65535).contains($0) ? $0 : nil } }

    private func add() {
        guard let typed else { return }
        mapper.setWanted(typed, true)
        text = ""
    }

    @ViewBuilder private var status: some View {
        switch mapper.state {
        case .off, .open: EmptyView()
        case .connecting: HStack(spacing: 6) { ProgressView().controlSize(.small); Text("正在连接") }
        case .refused(let why): problem(why)
        case .unreachable: problem("连不上“\(name)”，会继续重试。")
        case .failed(let why): HStack { problem(why); Spacer(); Button("重试") { mapper.retry() } }
        }
    }

    private func problem(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }
}

private struct PortRow: View {
    let entry: PortMapper.Entry
    let mapper: PortMapper

    var body: some View {
        HStack(spacing: 10) {
            Text(String(entry.port)).monospacedDigit().frame(width: 48, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.listening?.program ?? "没有看到程序在用").foregroundStyle(entry.listening == nil ? .secondary : .primary)
                if let folder = entry.listening?.folder { Text(folder).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head).help(folder) }
            }
            Spacer()
            if let address = entry.address, let url = entry.url {
                // Worth pointing out when the number is not the same.
                Text(address).monospacedDigit().foregroundStyle(entry.local == entry.port ? Color.secondary : .orange).textSelection(.enabled)
                    .help(entry.local == entry.port ? "" : "这台 Mac 的 \(String(entry.port)) 不能用或已经有别的程序在用，所以换了一个号")
                Button("复制地址", systemImage: "doc.on.doc") { copy(address) }.help("复制地址")
                Button("在浏览器中打开", systemImage: "safari") { NSWorkspace.shared.open(url) }.help("在浏览器中打开")
            }
            Toggle("映射 \(String(entry.port))", isOn: Binding(get: { entry.isWanted }, set: { mapper.setWanted(entry.port, $0) })).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
    }
}

/// The mapped ports in the menu bar, one submenu each.
struct PortsMenu: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        ForEach(app.store.devices) { device in
            let entries = (app.mappers[device.id]?.entries ?? []).filter { $0.local != nil }
            if !entries.isEmpty {
                Section("\(device.title) 的端口") {
                    ForEach(entries) { e in
                        Menu([e.address ?? "", e.listening?.label ?? ""].filter { !$0.isEmpty }.joined(separator: "  ")) {
                            Button("在浏览器中打开") { if let url = e.url { NSWorkspace.shared.open(url) } }
                            Button("复制地址") { copy(e.address ?? "") }
                        }
                    }
                }
            }
        }
    }
}

private extension ListeningPort {
    /// The project says more than the program, which is `node` most of the time.
    var label: String { folder.map { URL(fileURLWithPath: $0).lastPathComponent } ?? program }
}

@MainActor private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
