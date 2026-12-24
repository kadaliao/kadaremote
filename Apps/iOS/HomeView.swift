import KadaClientKit
import KadaCore
import SwiftUI

struct HomeView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var selected: UUID?
    @State private var adding = false
    @State private var onTailnet = LocalNetwork.hasTailnetAddress

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            List(selection: $selected) {
                if needsTailscale { tailscaleHint }
                if app.store.devices.isEmpty { emptyState } else {
                    Section("我的设备") {
                        ForEach(app.store.devices) { d in
                            NavigationLink(value: d.id) { DeviceRow(device: d, state: app.store.reachability[d.id] ?? .unknown, thumbnail: app.store.thumbnailURL(d.id)) }
                                .swipeActions { Button("删除", role: .destructive) { remove(d.id) } }
                        }
                    }
                }
                if !app.newcomers.isEmpty {
                    Section("发现的电脑") {
                        ForEach(app.newcomers) { found in
                            Button { selected = app.add(found).id } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: found.model.lowercased().contains("book") ? "laptopcomputer" : "desktopcomputer").font(.title3).frame(width: 34)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(found.name).foregroundStyle(.primary)
                                        Text(found.viaTailnet ? "在你的 Tailscale 网络里" : "在同一个局域网里").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("添加").font(.subheadline.weight(.medium)).foregroundStyle(.tint)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("KadaRemote")
            .toolbar { Button("添加电脑", systemImage: "plus") { adding = true }.accessibilityIdentifier("add") }
            .refreshable { await app.store.refresh() }
        } detail: {
            if let selected, app.store.device(selected) != nil { DeviceView(id: selected).id(selected) } else {
                ContentUnavailableView("选择一台电脑", systemImage: "desktopcomputer")
            }
        }
        .sheet(isPresented: $adding) { AddDeviceView() }
        .onChange(of: app.requested) { _, id in if let id { adding = false; selected = id; app.requested = nil } }
        .task(id: phase) {
            guard phase == .active else { return }
            app.discovery.start()
            while !Task.isCancelled {
                onTailnet = LocalNetwork.hasTailnetAddress
                await app.store.refresh()
                await app.discovery.probe(peers: app.knownPeers)
                try? await Task.sleep(for: .seconds(12))
            }
        }
    }

    private var needsTailscale: Bool {
        !onTailnet && app.store.devices.contains { d in d.addresses.contains { $0.hasPrefix("100.") } && app.store.reachability[d.id] == .offline }
    }

    private var tailscaleHint: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "network.slash").font(.title3).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("这台设备没有连上 Tailscale").font(.subheadline.weight(.medium))
                    Text("不在同一个局域网时，需要它才能连到电脑。").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("打开") { if let u = URL(string: "tailscale://") { openURL(u) } }.buttonStyle(.bordered)
            }
        }
    }

    private var emptyState: some View {
        Section {
            VStack(spacing: 14) {
                Image(systemName: "laptopcomputer.and.iphone").font(.system(size: 46, weight: .light)).foregroundStyle(.tint)
                Text("添加你的第一台电脑").font(.title3.weight(.semibold))
                Text("在 Mac 上打开 KadaRemote，扫描“本机”页里的二维码就能连上。").font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button { adding = true } label: { ButtonLabel(title: "添加电脑", symbol: "qrcode.viewfinder").frame(maxWidth: 220) }.buttonStyle(.borderedProminent).controlSize(.large)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 28)
        }
    }

    private func remove(_ id: UUID) {
        if selected == id { selected = nil }
        app.remove(id)
    }
}

private struct DeviceRow: View {
    let device: SavedDevice
    let state: Reachability
    let thumbnail: URL

    var body: some View {
        HStack(spacing: 13) {
            Group {
                if let image = UIImage(contentsOfFile: thumbnail.path) { Image(uiImage: image).resizable().aspectRatio(contentMode: .fill) } else {
                    Image(systemName: device.isLaptop ? "laptopcomputer" : "desktopcomputer").font(.title3).foregroundStyle(.tint)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.accentColor.opacity(0.12))
                }
            }
            .frame(width: 76, height: 48).clipShape(.rect(cornerRadius: 9)).saturation(state == .offline ? 0 : 1).opacity(state == .offline ? 0.6 : 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(device.title).font(.body.weight(.medium)).lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(state.isOnline ? Color.green : Color(.systemGray3)).frame(width: 7, height: 7)
                    Text(state.label)
                    if !device.os.isEmpty { Text(device.os) }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
