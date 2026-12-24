import KadaClientKit
import KadaCore
import SwiftUI

struct DeviceView: View {
    let id: UUID
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var desktop: DesktopModel?
    @State private var terminal: RemoteTerminal?
    @State private var files: FileTransfers?
    @State private var showsFiles = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var waking = false
    @State private var showsInfo = false

    var body: some View {
        if let device = app.store.device(id), let session = app.session(for: id) {
            content(device, session)
                .navigationTitle(device.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { menu(device) }
                .onAppear { session.open(); if files == nil { files = makeFiles(session) } }
                .onDisappear { if desktop == nil, terminal == nil { files?.close(); files = nil; app.closeSession(id) } }
                .sheet(isPresented: codeBinding(session)) {
                    if case .needsCode(let left) = session.link {
                        PairingCodeView(name: device.title, attemptsLeft: left, submit: session.submit(code:), cancel: session.cancelCode)
                            .presentationDetents([.medium, .large]).interactiveDismissDisabled()
                    } else {
                        ProgressView().presentationDetents([.medium, .large])
                    }
                }
                .fullScreenCover(item: $desktop) { model in
                    if let files { DesktopScreen(model: model, files: files) { desktop = nil; session.reloadApps() } }
                }
                .fullScreenCover(item: $terminal) { t in
                    TerminalScreen(terminal: t, name: device.title) {
                        terminal = nil
                        // It may have given up while the terminal went on trying.
                        session.open()
                    }
                }
                .sheet(isPresented: $showsFiles) { if let files { FilesView(files: files, session: session) } }
                .sheet(isPresented: $showsInfo) { DeviceInfoView(device: device, session: session) }
                .alert("重命名", isPresented: $renaming) {
                    TextField(device.name, text: $newName)
                    Button("好") { app.store.update(id) { $0.customName = newName.trimmingCharacters(in: .whitespaces).isEmpty ? nil : newName } }
                    Button("取消", role: .cancel) {}
                }
        }
    }

    private func makeFiles(_ session: RemoteSession) -> FileTransfers {
        FileTransfers(session: session, store: app.store, identity: app.identity, me: app.me, destination: .documentsDirectory)
    }

    /// Stays up between a wrong code and the next prompt.
    private func codeBinding(_ session: RemoteSession) -> Binding<Bool> {
        Binding(get: { if case .needsCode = session.link { true } else { false } }, set: { _ in })
    }

    private func enter(_ session: RemoteSession, viewOnly: Bool = false) { desktop = DesktopModel(session: session, viewOnly: viewOnly) }

    private func content(_ device: SavedDevice, _ session: RemoteSession) -> some View {
        let ready = session.link == .connected
        return ScrollView {
            VStack(spacing: 18) {
                VStack(spacing: 0) {
                    Button { enter(session) } label: {
                        ScreenPreview(image: session.thumbnail, dimmed: !ready)
                            .overlay { previewOverlay(device, session) }
                            .overlay(alignment: .bottomTrailing) {
                                if ready, let route = session.route {
                                    RouteBadge(route: route).font(.caption.weight(.medium))
                                        .padding(.horizontal, 9).padding(.vertical, 5)
                                        .background(.black.opacity(0.55), in: .capsule).padding(10)
                                }
                            }
                    }
                    .buttonStyle(.plain).disabled(!ready).accessibilityIdentifier("enter").accessibilityLabel("进入桌面")
                    HStack(spacing: 0) {
                        action("文件传输", "folder") { showsFiles = true }
                        if session.info?.terminal != nil { action("终端", "terminal") { terminal = app.terminal(for: id) } }
                        action("观看模式", "play.rectangle") { enter(session, viewOnly: true) }
                        action("虚拟屏幕", "rectangle.dashed", active: session.preferences.usesVirtual) { session.change { $0.fit = !$0.usesVirtual } }
                        if canShield(session) { action("隐私屏", shields(session) ? "eye.slash.fill" : "eye.slash", active: shields(session)) { session.change { $0.shield = $0.shield != true } } }
                    }
                    .disabled(!ready).opacity(ready ? 1 : 0.45).padding(.vertical, 8)
                }
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(.rect(cornerRadius: 20))

                if ready { choices(session) }
                if !session.apps.isEmpty { quickLaunch(session) }
            }
            .padding(16)
            .frame(maxWidth: 720).frame(maxWidth: .infinity)
        }
        .background(Color(.systemGroupedBackground))
    }

    private func canShield(_ session: RemoteSession) -> Bool { session.info?.screens == true }
    private func shields(_ session: RemoteSession) -> Bool { canShield(session) && session.preferences.shield == true }

    /// Says what entering will do to the computer.
    @ViewBuilder private func choices(_ session: RemoteSession) -> some View {
        let p = session.preferences
        VStack(alignment: .leading, spacing: 6) {
            if p.usesVirtual {
                Text(p.extends == true && canShield(session) ? "进入桌面时，电脑会多出一块虚拟屏幕，断开后移除。" : "进入桌面时，电脑会换成一块虚拟屏幕，断开后恢复。")
            }
            if shields(session) {
                Text("进入桌面后，电脑自己的显示器会变黑" + (p.lockAfter ?? true ? "，断开时锁定电脑。" : "。"))
            }
        }
        .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 6)
    }

    private func action(_ title: String, _ symbol: String, active: Bool = false, run: @escaping () -> Void) -> some View {
        Button(action: run) { ActionTile(title: title, symbol: symbol, active: active) }.buttonStyle(.plain)
    }

    @ViewBuilder private func previewOverlay(_ device: SavedDevice, _ session: RemoteSession) -> some View {
        switch session.link {
        case .connected:
            HStack(spacing: 6) { Text("进入桌面"); Image(systemName: "arrow.right") }
                .font(.headline).foregroundStyle(.white).padding(.horizontal, 20).padding(.vertical, 11)
                .background(.black.opacity(0.5), in: .capsule)
        case .failed(let why):
            VStack(spacing: 12) {
                Text(why).font(.subheadline).foregroundStyle(.white).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("重试") { session.retry() }.buttonStyle(.borderedProminent)
                    if !device.macs.isEmpty { Button(waking ? "正在唤醒" : "远程开机") { wake(device, session) }.buttonStyle(.bordered).tint(.white).disabled(waking) }
                }
            }
            .padding(20)
        default: ProgressView().controlSize(.large).tint(.white)
        }
    }

    private func wake(_ device: SavedDevice, _ session: RemoteSession) {
        waking = true
        Task {
            let asked = await app.wake(device)
            if asked {
                try? await Task.sleep(for: .seconds(6))
                session.retry()
            } else {
                app.alert = "唤醒需要同一网络里另一台开着的电脑帮忙，现在一台都没连上。"
            }
            waking = false
        }
    }

    private func quickLaunch(_ session: RemoteSession) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("快速启动").font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 8)], spacing: 14) {
                ForEach(session.apps) { a in
                    Button { session.launch(a); enter(session) } label: {
                        VStack(spacing: 6) {
                            AppIconImage(data: a.icon).frame(width: 46, height: 46)
                            Text(a.name).font(.caption).lineLimit(1)
                            Circle().fill(a.running ? Color.secondary : .clear).frame(width: 4, height: 4)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(16).background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
    }

    private func menu(_ device: SavedDevice) -> some View {
        Menu("更多", systemImage: "ellipsis.circle") {
            Button("重命名", systemImage: "pencil") { newName = device.customName ?? ""; renaming = true }
            Button("连接信息", systemImage: "info.circle") { showsInfo = true }
            Button("删除", systemImage: "trash", role: .destructive) { app.remove(id); dismiss() }
        }
    }
}

extension DesktopModel: Identifiable { nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) } }

struct DeviceInfoView: View {
    let device: SavedDevice
    let session: RemoteSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                LabeledContent("名称", value: device.name)
                LabeledContent("型号", value: device.model)
                LabeledContent("系统", value: device.os)
                if let route = session.route { LabeledContent("连接方式", value: route.detail) }
                if let v = session.info?.appVersion { LabeledContent("KadaRemote 版本", value: v) }
                Section("地址") { ForEach(device.addresses, id: \.self) { Text($0).font(.callout.monospaced()).textSelection(.enabled) } }
                if let key = device.key {
                    Section { Text(DeviceIdentity.fingerprint(key)).font(.callout.monospaced()).textSelection(.enabled) } header: { Text("身份指纹") } footer: {
                        Text("和电脑“本机”页里显示的一致，就说明连的是同一台电脑。")
                    }
                }
            }
            .navigationTitle("连接信息").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }
}
