import KadaClientKit
import SwiftUI

/// A shell on the computer, without its desktop.
struct TerminalScreen: View {
    let name: String
    let leave: () -> Void
    @State private var bridge: TerminalBridge
    @State private var asksToEnd = false
    @AppStorage("terminalFontSize") private var fontSize = TerminalFont.usual
    @Environment(\.scenePhase) private var phase
    @Environment(\.verticalSizeClass) private var height

    init(terminal: RemoteTerminal, name: String, leave: @escaping () -> Void) {
        self.name = name
        self.leave = leave
        _bridge = State(initialValue: TerminalBridge(terminal))
    }

    private var terminal: RemoteTerminal { bridge.terminal }
    private var hasShell: Bool { terminal.state == .open || terminal.state == .interrupted }
    /// On a phone lying on its side every line counts: the key bar takes over from the title bar.
    private var isLow: Bool { height == .compact && hasShell }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                TerminalSurface(bridge: bridge, fontSize: fontSize).padding(.horizontal, 4)
                TerminalStatus(terminal: terminal, leave: leave)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { if hasShell { keys } }
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar(isLow ? .hidden : .visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成", action: leave) }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(name).font(.subheadline.weight(.semibold)).lineLimit(1)
                        if !terminal.title.isEmpty, terminal.state == .open { Text(terminal.title).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                    }
                }
                ToolbarItem(placement: .primaryAction) { menu }
            }
        }
        .preferredColorScheme(.dark)
        .confirmationDialog("结束终端？", isPresented: $asksToEnd, titleVisibility: .visible) {
            Button("结束终端", role: .destructive) { terminal.end() }
        } message: { Text("里面正在运行的命令也会停止。只是离开的话点“完成”，命令会继续运行。") }
        .onChange(of: terminal.state) { _, now in if now == .open { bridge.focus() } }
        .onChange(of: phase) { _, now in if now == .active { terminal.resume() } }
        .onDisappear { bridge.close() }
    }

    private var keys: some View {
        HStack(spacing: 0) {
            if isLow { Button("完成", action: leave).font(.subheadline.weight(.medium)).padding(.leading, 8).padding(.trailing, 4) }
            TerminalKeys(bridge: bridge)
            if isLow { menu.labelStyle(.iconOnly).font(.system(size: 18)).frame(width: 40, height: 36).padding(.trailing, 4) }
        }
        .background(.bar)
    }

    private var menu: some View {
        Menu("终端选项", systemImage: "ellipsis.circle") {
            Button("粘贴", systemImage: "doc.on.clipboard") { bridge.paste() }
            ControlGroup {
                Button("缩小", systemImage: "textformat.size.smaller") { fontSize = TerminalFont.step(fontSize, by: -1) }
                Button("放大", systemImage: "textformat.size.larger") { fontSize = TerminalFont.step(fontSize, by: 1) }
            }
            .menuActionDismissBehavior(.disabled)
            Button("结束终端", systemImage: "xmark.circle", role: .destructive) { asksToEnd = true }.disabled(terminal.state != .open)
        }
    }
}

/// The keys phones lack. Buttons rather than key caps, so that swiping along the bar presses nothing.
private struct TerminalKeys: View {
    let bridge: TerminalBridge

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    key("esc") { bridge.press([0x1B]) }
                    key("tab") { bridge.press([0x09]) }
                    key("ctrl", active: bridge.control) { bridge.toggleControl() }
                    key("⌃C", name: "Control C") { bridge.press([0x03]) }
                    arrow("arrow.left", "左", .left)
                    arrow("arrow.down", "下", .down)
                    arrow("arrow.up", "上", .up)
                    arrow("arrow.right", "右", .right)
                    ForEach(["-", "/", "|", "~", "*", "$", "&"], id: \.self) { c in key(c) { bridge.press(Array(c.utf8)) } }
                    key("⌃D", name: "Control D") { bridge.press([0x04]) }
                    key("⌃Z", name: "Control Z") { bridge.press([0x1A]) }
                }
                .padding(.horizontal, 6)
            }
            Button { bridge.toggleKeyboard() } label: { Image(systemName: "keyboard").font(.system(size: 17)).frame(width: 40, height: 36).contentShape(.rect) }
                .buttonStyle(.plain).accessibilityLabel("显示或收起键盘").padding(.trailing, 6)
        }
        .frame(height: 46)
    }

    private func key(_ label: String, name: String? = nil, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(label).font(.system(size: label.count > 2 ? 13 : 16, weight: .medium)) }
            .buttonStyle(TerminalKeyStyle(active: active)).accessibilityLabel(name ?? label)
            .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func arrow(_ symbol: String, _ name: String, _ arrow: TerminalBridge.Arrow) -> some View {
        Button { bridge.press(arrow) } label: { Image(systemName: symbol).font(.system(size: 14, weight: .medium)) }
            .buttonStyle(TerminalKeyStyle()).buttonRepeatBehavior(.enabled).accessibilityLabel(name)
    }
}

private struct TerminalKeyStyle: ButtonStyle {
    var active = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(active ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .frame(minWidth: 40, minHeight: 36)
            .background(active ? AnyShapeStyle(.tint) : AnyShapeStyle(Color(configuration.isPressed ? .systemGray3 : .secondarySystemBackground)), in: .rect(cornerRadius: 7))
            .contentShape(.rect)
    }
}
