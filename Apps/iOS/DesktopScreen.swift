import KadaClientKit
import KadaCore
import SwiftUI
import UniformTypeIdentifiers

/// The remote desktop, full screen, with its floating controls.
struct DesktopScreen: View {
    @State var model: DesktopModel
    let files: FileTransfers
    let close: () -> Void
    @Environment(\.scenePhase) private var phase

    private var session: RemoteSession { model.session }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Surface(model: model).ignoresSafeArea().ignoresSafeArea(.keyboard)
            if session.stream == .starting || session.videoSize == .zero { opening }
            if session.stream == .interrupted { reconnecting }
            if model.pointerMode == .pointer, model.showsMouseButtons, model.keyboard == nil { MouseButtons(model: model) }
            if model.keyboard == .full || model.keyboard == .shortcuts { OwnKeyboard(model: model).transition(.move(edge: .bottom)) }
            ControlOverlay(model: model, files: files, close: leave)
            if let toast = model.toast { banner(toast, symbol: nil) }
            if session.screenLocked, session.stream == .live, model.keyboard == nil, !model.panelOpen { lockedHint }
        }
        .animation(.snappy(duration: 0.2), value: model.keyboard)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $model.filesOpen) { FilesView(files: files, session: session) }
        .alert("提示", isPresented: Binding(get: { session.notice != nil }, set: { if !$0 { session.notice = nil } })) {
            Button("好") { if session.stream == .off { leave() } }
        } message: { Text(session.notice ?? "") }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            if model.opensInLandscape { Orientation.request(.landscape) }
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .onChange(of: session.route) { old, new in
            guard let old, let new, old.kind != new.kind else { return }
            model.say(new.kind == .relay ? "直连断了，改走中转" : "已经打通直连")
        }
        .onChange(of: session.stream) { _, new in if new == .live { model.checkDisplay() } }
        .onChange(of: session.shielded) { _, on in if on { model.say("隐私屏已打开，电脑的显示器是黑的") } }
        .onChange(of: phase) { _, new in if new == .active { session.resume() } }
        .onChange(of: session.link) { _, new in if case .needsCode = new { leave() } }
    }

    private func leave() {
        model.closeKeyboard()
        model.leave()
        close()
    }

    private var opening: some View {
        ZStack {
            if let image = session.thumbnail { Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit).blur(radius: 14).opacity(0.5) }
            VStack(spacing: 14) {
                ProgressView().controlSize(.large).tint(.white)
                Text("正在进入 \(session.info?.name ?? "桌面")").foregroundStyle(.white.opacity(0.85))
                Button("取消", action: leave).buttonStyle(.bordered).tint(.white)
            }
        }
    }

    private var reconnecting: some View {
        HStack(spacing: 10) {
            ProgressView().tint(.white)
            Text("网络断开，正在重连")
            Button("退出", action: leave).buttonStyle(.bordered).controlSize(.small)
        }
        .font(.subheadline).foregroundStyle(.white)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.black.opacity(0.7), in: .capsule)
        .frame(maxHeight: .infinity, alignment: .top).padding(.top, 14)
    }

    private var lockedHint: some View {
        Button {
            // Wakes the login screen and puts the caret in its password field.
            session.perform(.wakeDisplay)
            model.openKeyboard()
        } label: {
            HStack(spacing: 8) { Image(systemName: "lock.fill"); Text("电脑已锁屏，点这里输入密码解锁") }
                .font(.subheadline.weight(.medium)).foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Color.accentColor.opacity(0.9), in: .capsule)
        }
        .buttonStyle(.plain)
        .frame(maxHeight: .infinity, alignment: .top).padding(.top, 14)
        .accessibilityIdentifier("unlock")
    }

    private func banner(_ text: String, symbol: String?) -> some View {
        HStack(spacing: 8) {
            if let symbol { Image(systemName: symbol) }
            Text(text)
        }
        .font(.subheadline).foregroundStyle(.white)
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(.black.opacity(0.7), in: .capsule)
        .frame(maxHeight: .infinity, alignment: .top).padding(.top, 14)
        .allowsHitTesting(false)
    }
}

/// The draggable ball and the panel it opens.
struct ControlOverlay: View {
    @Bindable var model: DesktopModel
    let files: FileTransfers
    let close: () -> Void
    /// Distance from the top as a share of the height, and which edge it sticks to.
    @AppStorage("ballHeight") private var height = 0.32
    @AppStorage("ballOnRight") private var onRight = true
    @State private var drag: CGSize = .zero
    @State private var dragging = false

    var body: some View {
        GeometryReader { g in
            let portrait = g.size.height > g.size.width
            let at = CGPoint(x: onRight ? g.size.width - 30 : 30, y: min(max(height * g.size.height, 40), g.size.height - 40))
            if model.panelOpen {
                Color.black.opacity(0.001).onTapGesture { model.panelOpen = false }.ignoresSafeArea()
                ControlPanel(model: model, files: files, close: close)
                    .frame(width: portrait ? nil : min(380, g.size.width * 0.5))
                    .frame(maxHeight: portrait ? g.size.height * 0.62 : g.size.height - 16)
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: portrait ? .bottom : onRight ? .trailing : .leading)
                    .transition(.move(edge: portrait ? .bottom : onRight ? .trailing : .leading).combined(with: .opacity))
            } else if model.keyboard == nil {
                Ball(stats: model.session.stats, route: model.session.route, live: model.session.stream == .live)
                    .opacity(dragging ? 1 : 0.62)
                    .position(x: at.x + drag.width, y: at.y + drag.height)
                    .gesture(DragGesture(minimumDistance: 6)
                        .onChanged { drag = $0.translation; dragging = true }
                        .onEnded { v in
                            let end = CGPoint(x: at.x + v.predictedEndTranslation.width, y: at.y + v.translation.height)
                            withAnimation(.snappy) {
                                onRight = end.x > g.size.width / 2
                                height = min(max(end.y / g.size.height, 0.06), 0.94)
                                drag = .zero
                                dragging = false
                            }
                        })
                    .onTapGesture { model.panelOpen = true }
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier("ball")
                    .accessibilityLabel("控制中心")
                    .accessibilityAddTraits(.isButton)
            }
        }
        .animation(.snappy(duration: 0.22), value: model.panelOpen)
        .ignoresSafeArea(.keyboard)
    }
}

private struct Ball: View {
    let stats: SessionStats
    let route: Route?
    let live: Bool

    private var color: Color { !live ? .gray : stats.latency < 60 ? .green : stats.latency < 130 ? .yellow : .red }

    var body: some View {
        ZStack {
            Circle().fill(.black.opacity(0.55))
            Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1)
            VStack(spacing: 0) {
                Text(live && stats.latency > 0 ? "\(stats.latency)" : "–").font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit()
                Text(live ? route?.title ?? "ms" : "ms").font(.system(size: route == nil ? 8 : 9, weight: .medium))
                    .foregroundStyle(route?.kind == .relay ? AnyShapeStyle(.orange) : AnyShapeStyle(.white.opacity(0.75)))
            }
            .foregroundStyle(.white)
            Circle().fill(color).frame(width: 7, height: 7).offset(x: 14, y: -14)
        }
        .frame(width: 46, height: 46)
        .contentShape(.circle.inset(by: -6))
    }
}

/// Left and right buttons that can be held while another finger moves the pointer.
private struct MouseButtons: View {
    let model: DesktopModel

    var body: some View {
        HStack(spacing: 10) {
            HoldButton(title: "左键") { model.hold(.left, $0) }
            HoldButton(title: "中键") { model.hold(.middle, $0) }.frame(width: 52)
            HoldButton(title: "右键") { model.hold(.right, $0) }
        }
        .frame(width: 250, height: 52)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 10)
    }

    private struct HoldButton: View {
        let title: String
        let change: (Bool) -> Void
        @State private var down = false

        var body: some View {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(down ? Color.accentColor.opacity(0.85) : .black.opacity(0.45), in: .rect(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.25)))
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { _ in if !down { down = true; change(true) } }
                    .onEnded { _ in down = false; change(false) })
                .accessibilityAddTraits(.isButton)
        }
    }
}

struct ControlPanel: View {
    @Bindable var model: DesktopModel
    let files: FileTransfers
    let close: () -> Void
    private var session: RemoteSession { model.session }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    quickActions
                    section("操作方式") {
                        Picker("操作方式", selection: $model.pointerMode) { ForEach(PointerMode.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented)
                        if model.pointerMode == .pointer {
                            Text("屏幕当触控板用，手指移动电脑的光标。适合要点得特别准的时候。").font(.caption).foregroundStyle(.secondary)
                            HStack { Text("光标速度").font(.subheadline); Slider(value: $model.pointerSpeed, in: 0.5...2.5) }
                            Toggle("显示鼠标按键", isOn: $model.showsMouseButtons).font(.subheadline)
                        } else {
                            Text("点哪里就按哪里，滑动推着内容走，滑块和窗口标题栏直接拖。竖着拿时左右滑是移动画面，捏合可以看全貌。长按是右键，长按后拖动可以选文字、搬东西。").font(.caption).foregroundStyle(.secondary)
                            Toggle("点输入框时自动弹出键盘", isOn: $model.keyboardFollowsTaps).font(.subheadline)
                        }
                    }
                    section("屏幕") { screens }
                    section("画质") { quality }
                    section("剪贴板与文件") { transferring }
                    if let route = session.route {
                        Text(route.detail + (route.kind == .relay ? "。延迟会高一些，Tailscale 会继续尝试直连。" : ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if session.info?.canControl == false {
                        Label("电脑没有给 KadaRemote 辅助功能权限，只能看不能操作。", systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.yellow)
                    }
                    Text("\(session.stats.width)×\(session.stats.height)  \(session.stats.fps) 帧  \(rate)  往返 \(session.stats.rtt) 毫秒  丢包 \(String(format: "%.1f", Double(session.stats.lossPermille) / 10))%")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                .padding(14)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(.regularMaterial, in: .rect(cornerRadius: 22))
        .clipShape(.rect(cornerRadius: 22))
    }

    private var rate: String { session.stats.kbps >= 1000 ? String(format: "%.1f Mbps", Double(session.stats.kbps) / 1000) : "\(session.stats.kbps) Kbps" }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(session.info?.name ?? "电脑").font(.headline).lineLimit(1)
                HStack(spacing: 5) {
                    Text("延迟 \(session.stats.latency) 毫秒").foregroundStyle(.secondary).monospacedDigit()
                    if let route = session.route { RouteBadge(route: route) }
                }
                .font(.caption)
            }
            Spacer()
            Button(role: .destructive, action: close) { Label("断开", systemImage: "xmark").font(.subheadline.weight(.medium)) }
                .buttonStyle(.bordered).tint(.red).accessibilityIdentifier("disconnect")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.quaternary.opacity(0.4))
    }

    private var quickActions: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 4), spacing: 4) {
            tile("键盘", "keyboard") { model.openKeyboard() }
            if session.info?.canCreateDisplay != false {
                tile("虚拟屏幕", "rectangle.dashed", active: model.isVirtual) { model.setVirtual(!model.isVirtual) }
            }
            if model.hasScreenChoices { tile("隐私屏", session.shielded ? "eye.slash.fill" : "eye.slash", active: session.shielded) { session.setShield(!session.shielded) } }
            tile("显示桌面", "menubar.dock.rectangle") { session.perform(.showDesktop) }
            tile("调度中心", "rectangle.3.group") { session.perform(.missionControl) }
            tile("启动台", "square.grid.3x3") { session.perform(.launchpad) }
            tile("聚焦搜索", "magnifyingglass") { session.perform(.spotlight); model.openKeyboard() }
            if model.isPhone { tile("旋转", "rotate.right") { rotate() } }
            if PictureInPicture.isSupported { tile("小窗", "pip.enter") { model.pip.start(); model.panelOpen = false } }
            tile("锁屏", "lock") { session.perform(.lockScreen); model.panelOpen = false }
            tile(session.viewOnly ? "仅观看中" : "仅观看", session.viewOnly ? "eye.fill" : "eye", active: session.viewOnly) { session.setViewOnly(!session.viewOnly) }
        }
    }

    private func rotate() {
        Orientation.request(Orientation.isPortrait ? .landscape : .portrait)
        model.panelOpen = false
    }

    private func tile(_ title: String, _ symbol: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { ActionTile(title: title, symbol: symbol, active: active) }.buttonStyle(.plain)
    }

    private func section(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }

    @ViewBuilder private var screens: some View {
        if session.displays.count > 1 {
            ForEach(session.displays) { d in
                Button { model.show(d) } label: {
                    HStack {
                        Image(systemName: d.isVirtual ? "rectangle.dashed" : "display").frame(width: 24)
                        Text(d.name).lineLimit(1)
                        Text(verbatim: "\(d.width)×\(d.height)").foregroundStyle(.secondary)
                        if d.isMain { Text("主屏").font(.caption2).padding(.horizontal, 5).padding(.vertical, 2).background(.quaternary, in: .capsule) }
                        Spacer()
                        if d.id == session.currentDisplay { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                    .font(.subheadline).contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        if session.info?.canCreateDisplay != false {
            Toggle(isOn: Binding(get: { model.isVirtual }, set: { model.setVirtual($0) })) {
                note("虚拟屏幕", "电脑多出一块只有远程看得到的屏幕，断开后自动移除。")
            }
            .accessibilityIdentifier("virtualToggle")
            if model.isVirtual { virtualOptions }
        }
        if model.hasScreenChoices {
            Toggle(isOn: Binding(get: { session.shielded }, set: { session.setShield($0) })) {
                note("隐私屏", "电脑自己的显示器变黑，旁边的人看不到你在做什么。")
            }
            .accessibilityIdentifier("shieldToggle")
            if session.preferences.shield == true {
                Toggle(isOn: Binding(get: { session.preferences.lockAfter ?? true }, set: { on in session.change { $0.lockAfter = on } })) {
                    note("断开后锁定电脑", "关掉的话，断开后显示器会直接露出桌面。")
                }
            }
        }
    }

    @ViewBuilder private var virtualOptions: some View {
        HStack {
            Text("大小").font(.subheadline)
            Spacer(minLength: 0)
            Picker("大小", selection: Binding(get: { model.virtualSize }, set: { model.setVirtualSize($0) })) {
                ForEach(VirtualSize.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu).lineLimit(1).fixedSize()
        }
        if model.virtualSize.isShaped {
            Picker("文字大小", selection: Binding(get: { session.preferences.fittedText }, set: { model.setText($0) })) {
                ForEach(FittedText.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
        }
        if model.hasScreenChoices {
            Picker("用法", selection: Binding(get: { model.extends }, set: { model.setExtends($0) })) {
                Text("只用它").tag(false)
                Text("当扩展屏").tag(true)
            }
            .pickerStyle(.segmented)
            Text(model.extends ? "电脑原来的显示器照常使用，点上面的列表在几块屏幕之间切换。" : "窗口都在这块屏幕上，电脑原来的显示器跟着显示同样的画面。")
                .font(.caption).foregroundStyle(.secondary)
            if model.extends {
                Button { session.perform(.bringWindow); model.panelOpen = false } label: { Label("把最前面的窗口移到正在看的屏幕", systemImage: "macwindow.on.rectangle") }
                    .buttonStyle(.bordered).font(.subheadline)
            }
        }
    }

    private func note(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var quality: some View {
        Picker("画质", selection: Binding(get: { session.preferences.quality }, set: { q in session.change { $0.quality = q } })) {
            ForEach(QualityLevel.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        Text(session.preferences.quality.detail).font(.caption).foregroundStyle(.secondary)
        Picker("帧率", selection: Binding(get: { session.preferences.fps }, set: { f in session.change { $0.fps = f } })) {
            ForEach([30, 60, 120], id: \.self) { Text("\($0) 帧").tag($0) }
        }
        .pickerStyle(.segmented)
        Toggle("播放电脑声音", isOn: Binding(get: { session.preferences.audio }, set: { a in session.change { $0.audio = a } })).font(.subheadline)
    }

    @ViewBuilder private var transferring: some View {
        HStack(spacing: 10) {
            // The system's paste button reads the clipboard without a permission prompt.
            PasteButton(supportedContentTypes: [.plainText, .image]) { items in
                guard let item = items.first else { return }
                if item.canLoadObject(ofClass: UIImage.self) {
                    _ = item.loadObject(ofClass: UIImage.self) { @Sendable image, _ in
                        guard let png = (image as? UIImage)?.pngData() else { return }
                        Task { @MainActor in model.paste(.png, png) }
                    }
                } else {
                    _ = item.loadObject(ofClass: String.self) { @Sendable text, _ in
                        guard let text else { return }
                        Task { @MainActor in model.paste(.text, Data(text.utf8)) }
                    }
                }
            }
            .buttonBorderShape(.capsule)
            Text("粘贴到电脑").font(.subheadline)
            Spacer()
            Button { model.filesOpen = true; model.panelOpen = false } label: { Label(files.title, systemImage: "folder").monospacedDigit() }.buttonStyle(.bordered).font(.subheadline)
        }
        Toggle("电脑上复制的内容同步到这里", isOn: $model.syncsClipboard).font(.subheadline)
    }
}
