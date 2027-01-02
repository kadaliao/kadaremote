import KadaClientKit
import KadaCore
import KadaHostKit
import SwiftUI
import UniformTypeIdentifiers

/// State of one remote desktop window.
@MainActor
@Observable
final class MacDesktop {
    let session: RemoteSession
    let files: FileTransfers
    var showsFiles = false
    private(set) var isFitted = false
    private(set) var toast: String?
    var capturesShortcuts: Bool { didSet { UserDefaults.standard.set(capturesShortcuts, forKey: "capturesShortcuts") } }
    var syncsClipboard: Bool { didSet { UserDefaults.standard.set(syncsClipboard, forKey: "syncsClipboard"); shareClipboard() } }

    @ObservationIgnored var viewport = Viewport()
    @ObservationIgnored private let clipboard = ClipboardMonitor()
    @ObservationIgnored private let viewOnly: Bool
    @ObservationIgnored private var started = false
    @ObservationIgnored private var refit: Task<Void, Never>?
    @ObservationIgnored private var fittedArea = CGSize.zero
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    init(session: RemoteSession, files: FileTransfers, viewOnly: Bool) {
        self.session = session
        self.files = files
        self.viewOnly = viewOnly
        let d = UserDefaults.standard
        d.register(defaults: ["capturesShortcuts": true, "syncsClipboard": true])
        capturesShortcuts = d.bool(forKey: "capturesShortcuts")
        syncsClipboard = d.bool(forKey: "syncsClipboard")
        clipboard.onChange = { [weak self] kind, data in self?.session.sendClipboard(kind, data) }
        session.onClipboard = { [weak self] kind, data in
            guard let self, syncsClipboard else { return }
            clipboard.set(kind, data)
        }
        shareClipboard()
    }

    private func shareClipboard() {
        clipboard.stop()
        if syncsClipboard, !viewOnly { clipboard.start() }
    }

    func areaChanged(_ area: CGRect) {
        guard area.width > 100, area.height > 100 else { return }
        viewport.area = area
        if !started {
            started = true
            isFitted = session.preferences.usesVirtual
            fittedArea = area.size
            session.enterDesktop(viewOnly: viewOnly, selection: isFitted ? fittedSelection : .main)
        } else if isFitted {
            // Wait until the window has its new size: every step would resize the computer's screen.
            refit?.cancel()
            guard area.size != fittedArea else { return }
            refit = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, !Task.isCancelled, isFitted else { return }
                fittedArea = viewport.area.size
                session.show(fittedSelection)
            }
        }
    }

    private var fittedSelection: DisplaySelection {
        let (w, h) = session.preferences.fittedText.size(for: viewport.area.size, phone: false)
        return .fitted(width: w, height: h)
    }

    func setFitted(_ on: Bool) {
        isFitted = on
        fittedArea = viewport.area.size
        session.change { $0.fit = on }
        session.show(on ? fittedSelection : .main)
    }

    func setFittedText(_ size: FittedText) {
        session.change { $0.fittedText = size }
        if isFitted { session.show(fittedSelection) }
    }

    func show(_ display: DisplayInfo) {
        if isFitted { isFitted = false; session.change { $0.fit = false } }
        session.show(.physical(display.id))
    }

    func syncContentSize() {
        let display = session.displays.first { $0.id == session.currentDisplay }
        let size = display.map { CGSize(width: $0.width, height: $0.height) } ?? session.videoSize
        if size.width > 0, size != viewport.content { viewport.content = size }
    }

    func say(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { self?.toast = nil }
        }
    }

    func close() {
        refit?.cancel()
        clipboard.stop()
        files.close()
        session.leaveDesktop()
    }
}

struct DesktopWindow: View {
    let id: UUID
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var model: MacDesktop?

    var body: some View {
        ZStack {
            Color.black
            if let model { content(model) }
        }
        .navigationTitle(app.store.device(id)?.title ?? "远程桌面")
        .navigationSubtitle(model.map(subtitle) ?? "")
        .toolbarBackground(.visible, for: .windowToolbar)
        .toolbar { if let model { DesktopToolbar(model: model) } }
        .onAppear(perform: open)
        .onDisappear {
            model?.close()
            model = nil
            app.desktops.remove(id)
        }
    }

    private func open() {
        guard model == nil else { return }
        guard let session = app.session(for: id) else { dismiss(); return }
        app.desktops.insert(id)
        let files = FileTransfers(session: session, store: app.store, identity: app.identity, me: app.me, destination: .downloadsDirectory)
        model = MacDesktop(session: session, files: files, viewOnly: app.watching[id] ?? false)
    }

    private func subtitle(_ m: MacDesktop) -> String {
        guard m.session.stream == .live, m.session.stats.latency > 0 else { return "" }
        return (m.session.route.map { $0.title + "，" } ?? "") + "\(m.session.stats.latency) 毫秒，\(m.session.stats.fps) 帧"
    }

    private func content(_ desktop: MacDesktop) -> some View {
        @Bindable var model = desktop
        let session = model.session
        return ZStack {
            MacSurface(model: model)
            if session.stream == .starting || session.videoSize == .zero {
                VStack(spacing: 14) {
                    ProgressView().controlSize(.large)
                    Text(waitingText(session)).foregroundStyle(.white.opacity(0.85))
                }
            }
            if session.stream == .interrupted { pill { ProgressView().controlSize(.small); Text("网络断开，正在重连") } }
            if session.screenLocked, session.stream == .live { pill { Image(systemName: "lock.fill"); Text("对方已锁屏，直接输入密码就能解锁") } }
            if let toast = model.toast { pill { Text(toast) } }
        }
        .environment(\.colorScheme, .dark)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { @Sendable url, _ in
                    guard let url else { return }
                    Task { @MainActor in desktop.files.upload(url); desktop.say("正在发送 \(url.lastPathComponent)，会放到对方的“下载”文件夹") }
                }
            }
            return true
        }
        .sheet(isPresented: $model.showsFiles) { MacFilesView(files: model.files, home: session.info?.home ?? "~") }
        .alert("提示", isPresented: Binding(get: { session.notice != nil }, set: { if !$0 { session.notice = nil } })) {
            Button("好") { if session.stream == .off { dismiss() } }
        } message: { Text(session.notice ?? "") }
    }

    private func waitingText(_ session: RemoteSession) -> String {
        if case .failed(let why) = session.link { return why }
        return "正在进入 \(session.info?.name ?? "桌面")"
    }

    private func pill(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 8, content: content)
            .foregroundStyle(.white).padding(.horizontal, 14).padding(.vertical, 8).background(.black.opacity(0.7), in: .capsule)
            .frame(maxHeight: .infinity, alignment: .top).padding(.top, 12).allowsHitTesting(false)
    }
}

private struct DesktopToolbar: ToolbarContent {
    @Bindable var model: MacDesktop
    private var session: RemoteSession { model.session }

    var body: some ToolbarContent {
        let physical = session.displays.filter { !$0.isVirtual }
        if physical.count > 1, !model.isFitted {
            ToolbarItem {
                Picker("屏幕", selection: Binding(get: { session.currentDisplay }, set: { id in physical.first { $0.id == id }.map(model.show) })) {
                    ForEach(physical) { Text($0.name).tag($0.id) }
                }
                .pickerStyle(.segmented)
            }
        }
        ToolbarItemGroup {
            if session.info?.canCreateDisplay != false {
                Toggle(isOn: Binding(get: { model.isFitted }, set: { model.setFitted($0) })) { Label("跟随窗口大小", systemImage: "arrow.up.left.and.arrow.down.right.rectangle") }
                    .help("让对方的屏幕变成和这个窗口一样的大小")
            }
            Menu("快捷操作", systemImage: "command") {
                Button("调度中心") { session.perform(.missionControl) }
                Button("显示桌面") { session.perform(.showDesktop) }
                Button("启动台") { session.perform(.launchpad) }
                Button("聚焦搜索") { session.perform(.spotlight) }
                Divider()
                Button("强制退出应用") { session.chord([KeyMap.leftOption, KeyMap.leftCommand], KeyMap.escape) }
                Button("锁屏") { session.perform(.lockScreen) }
                Divider()
                Toggle("⌘Tab 等系统快捷键发给对方", isOn: $model.capturesShortcuts)
            }
            Menu("画面与声音", systemImage: "slider.horizontal.3") {
                Picker("画质", selection: Binding(get: { session.preferences.quality }, set: { q in session.change { $0.quality = q } })) { ForEach(QualityLevel.allCases) { Text($0.title).tag($0) } }
                Picker("帧率", selection: Binding(get: { session.preferences.fps }, set: { f in session.change { $0.fps = f } })) { ForEach([30, 60, 120], id: \.self) { Text("\($0) 帧").tag($0) } }
                if model.isFitted {
                    Picker("文字大小", selection: Binding(get: { session.preferences.fittedText }, set: { model.setFittedText($0) })) { ForEach(FittedText.allCases) { Text($0.title).tag($0) } }
                }
                Toggle("播放对方的声音", isOn: Binding(get: { session.preferences.audio }, set: { a in session.change { $0.audio = a } }))
                Divider()
                if session.info?.screens == true {
                    Toggle("隐私屏：对方的显示器变黑", isOn: Binding(get: { session.shielded }, set: { session.setShield($0) }))
                    if session.preferences.shield == true {
                        Toggle("断开后锁定对方", isOn: Binding(get: { session.preferences.lockAfter ?? true }, set: { on in session.change { $0.lockAfter = on } }))
                    }
                    Divider()
                }
                Toggle("仅观看", isOn: Binding(get: { session.viewOnly }, set: { session.setViewOnly($0) }))
                Toggle("同步剪贴板", isOn: $model.syncsClipboard)
                Divider()
                if let route = session.route { Text(route.detail) }
                Text("\(session.stats.width)×\(session.stats.height)，\(String(format: "%.1f", Double(session.stats.kbps) / 1000)) Mbps，丢包 \(String(format: "%.1f", Double(session.stats.lossPermille) / 10))%")
            }
            Button(model.files.title, systemImage: "folder") { model.showsFiles = true }
        }
    }
}
