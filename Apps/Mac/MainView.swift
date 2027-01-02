import KadaClientKit
import KadaCore
import KadaHostKit
import SwiftUI

struct MainView: View {
    enum Item: Hashable { case thisMac, device(UUID) }

    @Environment(AppModel.self) private var app
    @Environment(HostModel.self) private var host
    @State private var selection: Item? = .thisMac
    @State private var adding = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            List(selection: $selection) {
                Label("本机", systemImage: "macbook.and.iphone").badge(host.isReady ? 0 : 1).tag(Item.thisMac)
                Section("我的设备") {
                    ForEach(app.store.devices) { d in
                        DeviceRow(device: d, state: app.store.reachability[d.id] ?? .unknown).tag(Item.device(d.id))
                            .contextMenu { Button("删除", role: .destructive) { remove(d.id) } }
                    }
                    if app.store.devices.isEmpty { Text("还没有添加电脑").foregroundStyle(.secondary).font(.callout) }
                }
                if !newcomers.isEmpty {
                    Section("发现的电脑") {
                        ForEach(newcomers) { found in
                            HStack {
                                Label(found.name, systemImage: found.model.lowercased().contains("book") ? "laptopcomputer" : "desktopcomputer").lineLimit(1)
                                Spacer()
                                Button("添加") { selection = .device(app.add(found).id) }.controlSize(.small)
                            }
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 240)
            .toolbar { Button("添加电脑", systemImage: "plus") { adding = true } }
        } detail: {
            switch selection {
            case .device(let id) where app.store.device(id) != nil: DevicePage(id: id).id(id)
            default: ThisMacView()
            }
        }
        .sheet(isPresented: $adding) { AddSheet() }
        .onChange(of: app.requested, initial: true) { _, id in if let id { adding = false; selection = .device(id); app.requested = nil } }
        .task {
            // `-autoOpen <pairing link>` goes straight to that computer's desktop, for tests.
            if let link = UserDefaults.standard.string(forKey: "autoOpen"), let url = URL(string: link), app.open(url), let id = app.requested {
                Task {
                    try? await Task.sleep(for: .seconds(5))
                    app.watching[id] = false
                    openWindow(id: "desktop", value: id)
                }
            }
            app.discovery.start()
            while !Task.isCancelled {
                await app.store.refresh()
                await app.discovery.probe(peers: app.knownPeers + (host.service.tailscale?.peers ?? []))
                try? await Task.sleep(for: .seconds(12))
            }
        }
    }

    /// Bonjour also finds this Mac itself.
    private var newcomers: [DiscoveredDevice] { app.newcomers.filter { $0.fingerprint != host.service.fingerprint } }

    private func remove(_ id: UUID) {
        if selection == .device(id) { selection = .thisMac }
        app.remove(id)
    }
}

private struct DeviceRow: View {
    let device: SavedDevice
    let state: Reachability

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: device.isLaptop ? "laptopcomputer" : "desktopcomputer").foregroundStyle(.tint).frame(width: 22)
            Text(device.title).lineLimit(1)
            Spacer()
            Circle().fill(state.isOnline ? Color.green : .secondary.opacity(0.4)).frame(width: 7, height: 7).accessibilityLabel(state.label)
        }
    }
}

private struct AddSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("添加电脑").font(.title3.weight(.semibold))
            Text("填 Tailscale 的 IP 或设备名、局域网 IP，或者粘贴另一台 Mac 上复制的配对链接。").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("例如 100.64.0.2 或 mac-mini", text: $text).textFieldStyle(.roundedBorder).onSubmit(add)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("添加", action: add).keyboardShortcut(.defaultAction).disabled(!AppModel.canAdd(text))
            }
        }
        .padding(20).frame(width: 420)
    }

    private func add() { if app.add(text) { dismiss() } }
}

struct DevicePage: View {
    let id: UUID
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @State private var files: FileTransfers?
    @State private var showsFiles = false
    @State private var showsPorts = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var waking = false

    var body: some View {
        if let device = app.store.device(id), let session = app.session(for: id) {
            ScrollView {
                VStack(spacing: 18) {
                    card(device, session)
                    if !session.apps.isEmpty { quickLaunch(session) }
                    details(device, session)
                }
                .padding(20).frame(maxWidth: 760).frame(maxWidth: .infinity)
            }
            .navigationTitle(device.title)
            .toolbar {
                StatusChip(state: session.link == .connected ? .online(milliseconds: 0) : app.store.reachability[id] ?? .unknown)
                Menu("更多", systemImage: "ellipsis.circle") {
                    Button("重命名") { newName = device.customName ?? ""; renaming = true }
                    Button("删除", role: .destructive) { app.remove(id) }
                }
            }
            .onAppear { session.open(); if session.link == .connected { session.reloadApps(); session.reloadThumbnail() } }
            .onDisappear { files?.close(); files = nil; if !app.desktops.contains(id) { app.closeSession(id) } }
            .sheet(isPresented: Binding(get: { if case .needsCode = session.link { true } else { false } }, set: { _ in })) {
                if case .needsCode(let left) = session.link {
                    PairingCodeView(name: device.title, attemptsLeft: left, submit: session.submit(code:), cancel: session.cancelCode)
                }
            }
            .sheet(isPresented: $showsPorts) { PortsView(mapper: app.mapper(for: id), name: device.title) }
            .sheet(isPresented: $showsFiles) { if let files { MacFilesView(files: files, home: session.info?.home ?? "~") } }
            .alert("重命名", isPresented: $renaming) {
                TextField(device.name, text: $newName)
                Button("好") { app.store.update(id) { $0.customName = newName.trimmingCharacters(in: .whitespaces).isEmpty ? nil : newName } }
                Button("取消", role: .cancel) {}
            }
            .alert("提示", isPresented: Binding(get: { app.alert != nil }, set: { if !$0 { app.alert = nil } })) { Button("好") {} } message: { Text(app.alert ?? "") }
        }
    }

    private func enter(viewOnly: Bool = false) {
        app.watching[id] = viewOnly
        openWindow(id: "desktop", value: id)
    }

    private func card(_ device: SavedDevice, _ session: RemoteSession) -> some View {
        let ready = session.link == .connected
        return VStack(spacing: 0) {
            Button { enter() } label: { ScreenPreview(image: session.thumbnail, dimmed: !ready).overlay { overlay(device, session) } }
                .buttonStyle(.plain).disabled(!ready && !isFailed(session)).accessibilityLabel("进入桌面")
            HStack(spacing: 0) {
                FilesTile(files: files) {
                    if files == nil { files = FileTransfers(session: session, store: app.store, identity: app.identity, me: app.me, destination: .downloadsDirectory) }
                    showsFiles = true
                }
                if session.info?.terminal != nil { tile("终端", "terminal") { openWindow(id: "terminal", value: id) } }
                if session.info?.ports != nil { tile("端口映射", "point.3.connected.trianglepath.dotted", active: app.mappers[id]?.choices.wantsAny == true) { showsPorts = true } }
                tile("观看模式", "play.rectangle") { enter(viewOnly: true) }
                tile("跟随窗口大小", "arrow.up.left.and.arrow.down.right.rectangle", active: session.preferences.usesVirtual) { session.change { $0.fit = !$0.usesVirtual } }
            }
            .padding(.vertical, 6).disabled(!ready).opacity(ready ? 1 : 0.45)
        }
        .background(.background.secondary).clipShape(.rect(cornerRadius: 14))
    }

    private func isFailed(_ s: RemoteSession) -> Bool { if case .failed = s.link { true } else { false } }

    private func tile(_ title: String, _ symbol: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { ActionTile(title: title, symbol: symbol, active: active) }.buttonStyle(.plain)
    }

    @ViewBuilder private func overlay(_ device: SavedDevice, _ session: RemoteSession) -> some View {
        switch session.link {
        case .connected:
            HStack(spacing: 6) { Text("进入桌面"); Image(systemName: "arrow.right") }
                .font(.title3.weight(.medium)).foregroundStyle(.white).padding(.horizontal, 20).padding(.vertical, 11).background(.black.opacity(0.5), in: .capsule)
        case .failed(let why):
            VStack(spacing: 12) {
                Text(why).foregroundStyle(.white).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 420)
                HStack {
                    Button("重试") { session.retry() }.buttonStyle(.borderedProminent)
                    if !device.macs.isEmpty { Button(waking ? "正在唤醒" : "远程开机") { wake(device, session) }.disabled(waking) }
                }
            }
        default: ProgressView().controlSize(.large).tint(.white)
        }
    }

    private func wake(_ device: SavedDevice, _ session: RemoteSession) {
        waking = true
        Task {
            // This Mac may be on the same network, other online computers might be as well.
            WakeOnLAN.send(device.macs)
            _ = await app.wake(device)
            try? await Task.sleep(for: .seconds(6))
            session.retry()
            waking = false
        }
    }

    private func quickLaunch(_ session: RemoteSession) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("快速启动").font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 8)], spacing: 12) {
                ForEach(session.apps) { a in
                    Button { session.launch(a); enter() } label: {
                        VStack(spacing: 5) {
                            AppIconImage(data: a.icon).frame(width: 44, height: 44)
                            Text(a.name).font(.caption).lineLimit(1)
                            Circle().fill(a.running ? Color.secondary : .clear).frame(width: 4, height: 4)
                        }
                        .frame(maxWidth: .infinity).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(16).background(.background.secondary, in: .rect(cornerRadius: 14))
    }

    private func details(_ device: SavedDevice, _ session: RemoteSession) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 8) {
            GridRow { Text("型号").foregroundStyle(.secondary); Text([device.model, device.os].filter { !$0.isEmpty }.joined(separator: "，")) }
            GridRow { Text("地址").foregroundStyle(.secondary); Text(device.addresses.joined(separator: "\n")).textSelection(.enabled) }
            if let key = device.key { GridRow { Text("身份指纹").foregroundStyle(.secondary); Text(DeviceIdentity.fingerprint(key)).monospaced().textSelection(.enabled) } }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(16).background(.background.secondary, in: .rect(cornerRadius: 14))
    }
}
