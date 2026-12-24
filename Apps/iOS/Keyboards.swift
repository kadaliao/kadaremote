import KadaClientKit
import KadaCore
import SwiftUI

extension EnvironmentValues {
    /// Keys that let the picture behind them show through.
    @Entry var glassKeys = false
}

/// A key cap. Holding a repeating key repeats it.
struct KeyCap: View {
    var label: String = ""
    var symbol: String?
    var caption: String?
    var state = StickyState.off
    var repeats = false
    let action: () -> Void
    @Environment(\.glassKeys) private var glass
    @State private var down = false
    @State private var repeating: Task<Void, Never>?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7).fill(fill)
            if glass { RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.22), lineWidth: 0.5) }
            VStack(spacing: 1) {
                if let symbol { Image(systemName: symbol).font(.system(size: 15, weight: .medium)) } else {
                    Text(label).font(.system(size: label.count > 2 ? 12 : 16, weight: .medium)).lineLimit(1).minimumScaleFactor(0.6)
                }
                if let caption { Text(caption).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7) }
            }
            .padding(.horizontal, 2)
            .foregroundStyle(state == .off && !glass ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
            .shadow(color: .black.opacity(glass ? 0.8 : 0), radius: 1.5)
            if state == .locked { Capsule().fill(.white).frame(width: 12, height: 2).frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 4) }
        }
        .contentShape(.rect)
        .gesture(DragGesture(minimumDistance: 0).onChanged { _ in press() }.onEnded { _ in lift() })
        .accessibilityElement()
        .accessibilityLabel(caption ?? label)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
    }

    private var fill: AnyShapeStyle {
        if state != .off { return AnyShapeStyle(.tint) }
        if glass { return AnyShapeStyle(.black.opacity(down ? 0.85 : 0.4)) }
        return AnyShapeStyle(down ? Color(.systemGray3) : Color(.secondarySystemGroupedBackground))
    }

    private func press() {
        guard !down else { return }
        down = true
        UISelectionFeedbackGenerator().selectionChanged()
        action()
        guard repeats else { return }
        repeating = Task {
            try? await Task.sleep(for: .milliseconds(420))
            while !Task.isCancelled { action(); try? await Task.sleep(for: .milliseconds(45)) }
        }
    }

    private func lift() {
        down = false
        repeating?.cancel()
        repeating = nil
    }
}

/// Above every keyboard page: page tabs, modifiers and the keys phones lack.
struct KeyboardBar: View {
    static let height: CGFloat = 42
    let model: DesktopModel
    @Environment(\.glassKeys) private var glass

    var body: some View {
        HStack(spacing: 6) {
            KeyboardMenu(model: model) {
                HStack(spacing: 3) {
                    Text(model.keyboard?.rawValue ?? "").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .bold))
                }
                .padding(.horizontal, 9).frame(height: 34)
                .background(glass ? Color.black.opacity(0.4) : Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 7))
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    if !model.composing.isEmpty { Text(model.composing).font(.callout).underline().padding(.horizontal, 6) }
                    ForEach(StickyKeys.all, id: \.usage) { k in
                        KeyCap(label: k.label, state: model.sticky[k.usage] ?? .off) { model.cycle(k.usage) }.frame(width: 38, height: 34).accessibilityLabel(k.name)
                    }
                    if model.keyboard != .text { KeyCap(label: "中/英") { model.switchInputSource() }.frame(width: 44, height: 34).accessibilityLabel("切换电脑输入法") }
                    KeyCap(label: "esc") { model.press(KeyMap.escape) }.frame(width: 40, height: 34)
                    KeyCap(label: "tab") { model.press(KeyMap.tab) }.frame(width: 40, height: 34)
                    ForEach(Arrows.all, id: \.usage) { a in
                        KeyCap(symbol: a.symbol, caption: nil, repeats: true) { model.press(a.usage) }.frame(width: 36, height: 34)
                    }
                }
            }
            Button { model.closeKeyboard() } label: { Image(systemName: "keyboard.chevron.compact.down").font(.system(size: 17)).frame(width: 38, height: 34).contentShape(.rect) }
                .buttonStyle(.plain)
                .accessibilityLabel("收起键盘")
        }
        .padding(.horizontal, 6)
        .frame(height: Self.height)
        .background(glass ? AnyShapeStyle(.black.opacity(0.25)) : AnyShapeStyle(.regularMaterial), in: .rect(cornerRadius: 12))
        .padding(.horizontal, 4)
    }
}

private struct KeyboardMenu<Label: View>: View {
    let model: DesktopModel
    @ViewBuilder let label: Label

    var body: some View {
        Menu {
            ForEach(DesktopModel.KeyboardTab.allCases) { tab in Button(tab.rawValue) { model.pickKeyboard(tab) } }
        } label: { label }
            .accessibilityIdentifier("keyboardTab")
    }
}

/// The keyboards drawn by this app. On a phone lying on its side they are low and lie
/// over the picture like glass; elsewhere they take the place of the system's keyboard.
struct OwnKeyboard: View {
    let model: DesktopModel
    @Environment(\.verticalSizeClass) private var height

    var body: some View {
        let wide = height == .compact
        GeometryReader { g in
            let bottom = g.frame(in: .global).maxY + (wide ? 0 : g.safeAreaInsets.bottom)
            page(wide)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { model.keyboardCovers(bottom - $0) }
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .ignoresSafeArea(.container, edges: wide ? .bottom : [])
    }

    @ViewBuilder private func page(_ wide: Bool) -> some View {
        let full = model.keyboard == .full
        if wide {
            VStack(spacing: 4) {
                if full {
                    FullKeyboard(model: model, slim: true).frame(height: 176)
                } else {
                    KeyboardBar(model: model)
                    ShortcutPad(model: model, slim: true).frame(height: 100)
                }
            }
            .padding(.bottom, 4)
            // Between the keys as well: a near miss must not click on the computer.
            .background(.black.opacity(0.14), in: .rect(cornerRadius: 12))
            .contentShape(.rect)
            .onTapGesture {}
            .environment(\.glassKeys, true)
        } else {
            VStack(spacing: 0) {
                KeyboardBar(model: model).padding(.top, 4)
                if full { FullKeyboard(model: model).frame(height: 252) } else { ShortcutPad(model: model).frame(height: 232) }
            }
            .frame(maxWidth: .infinity)
            .background(.regularMaterial, ignoresSafeAreaEdges: .bottom)
            .contentShape(.rect)
            .onTapGesture {}
        }
    }
}

enum StickyKeys {
    static let all: [(label: String, name: String, usage: UInt16)] = [
        ("⌘", "Command", KeyMap.leftCommand), ("⌥", "Option", KeyMap.leftOption), ("⌃", "Control", KeyMap.leftControl), ("⇧", "Shift", KeyMap.leftShift),
    ]
}

enum Arrows {
    static let all: [(symbol: String, usage: UInt16)] = [
        ("arrow.left", KeyMap.left), ("arrow.down", KeyMap.down), ("arrow.up", KeyMap.up), ("arrow.right", KeyMap.right),
    ]
}

struct ShortcutPad: View {
    let model: DesktopModel
    var slim = false

    private struct Shortcut: Identifiable {
        let keys: String, name: String, modifiers: [UInt16], usage: UInt16
        var id: String { keys }
        init(_ keys: String, _ name: String, _ modifiers: [UInt16], _ usage: UInt16) { self.keys = keys; self.name = name; self.modifiers = modifiers; self.usage = usage }
    }

    private static let cmd = KeyMap.leftCommand, shift = KeyMap.leftShift, ctrl = KeyMap.leftControl, opt = KeyMap.leftOption
    private static let items: [Shortcut] = [
        .init("⌘C", "复制", [cmd], 0x06), .init("⌘V", "粘贴", [cmd], 0x19), .init("⌘X", "剪切", [cmd], 0x1B), .init("⌘Z", "撤销", [cmd], 0x1D),
        .init("⇧⌘Z", "重做", [shift, cmd], 0x1D), .init("⌘A", "全选", [cmd], 0x04), .init("⌘S", "保存", [cmd], 0x16), .init("⌘F", "查找", [cmd], 0x09),
        .init("⌘Tab", "切换应用", [cmd], KeyMap.tab), .init("⌘`", "切换窗口", [cmd], 0x35), .init("⌘W", "关闭窗口", [cmd], 0x1A), .init("⌘Q", "退出应用", [cmd], 0x14),
        .init("⌘N", "新建", [cmd], 0x11), .init("⌘T", "新标签页", [cmd], 0x17), .init("⌘R", "刷新", [cmd], 0x15), .init("⌘L", "地址栏", [cmd], 0x0F),
        .init("⌘空格", "聚焦搜索", [cmd], KeyMap.space), .init("⌃空格", "切换输入法", [ctrl], KeyMap.space), .init("⌃C", "中断", [ctrl], 0x06), .init("⌘↩\u{FE0E}", "发送", [cmd], KeyMap.returnKey),
        .init("⇧⌘4", "区域截图", [shift, cmd], 0x21), .init("⌘,", "设置", [cmd], 0x36), .init("⌥⌘Esc", "强制退出", [opt, cmd], KeyMap.escape), .init("⌘M", "最小化", [cmd], 0x10),
    ] + (1...12).map { .init("F\($0)", "功能键", [], KeyMap.function($0)) }

    var body: some View {
        if slim {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHGrid(rows: Array(repeating: GridItem(.fixed(45), spacing: 5), count: 2), spacing: 5) { keys(width: 72) }.padding(.horizontal, 4)
            }
        } else {
            ScrollView { LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 7)], spacing: 7) { keys() }.padding(8) }
        }
    }

    private func keys(width: CGFloat? = nil) -> some View {
        ForEach(Self.items) { s in
            // Scrolling through the pad must not press what the finger starts on.
            Button { UISelectionFeedbackGenerator().selectionChanged(); model.session.chord(s.modifiers, s.usage) } label: {
                KeyFace(label: s.keys, caption: s.name).frame(width: width, height: slim ? 45 : 48)
            }
            .buttonStyle(.plain).accessibilityLabel(s.name)
        }
    }
}

/// Looks like a `KeyCap` but leaves the pressing to a button around it.
private struct KeyFace: View {
    let label: String, caption: String
    @Environment(\.glassKeys) private var glass

    var body: some View {
        VStack(spacing: 1) {
            Text(label).font(.system(size: label.count > 2 ? 12 : 16, weight: .medium)).lineLimit(1).minimumScaleFactor(0.6)
            Text(caption).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(glass ? Color.black.opacity(0.4) : Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 7))
        .overlay { if glass { RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.22), lineWidth: 0.5) } }
        .contentShape(.rect)
    }
}

/// A computer keyboard with sticky modifiers and repeating keys.
struct FullKeyboard: View {
    let model: DesktopModel
    /// Fewer and lower rows, with the page menu and the closing key among them.
    var slim = false

    private enum Key { case char(String, String, UInt16), named(String, UInt16, Double), symbol(String, UInt16, Double), sticky(String, UInt16, Double), source(Double), pages(Double), close(Double) }

    private static let rows: [[Key]] = [
        [.named("esc", KeyMap.escape, 1.2)] + (1...12).map { .named("F\($0)", KeyMap.function($0), 1) } + [.named("⌦", KeyMap.forwardDelete, 1.2)],
        digits + [.symbol("delete.left", KeyMap.delete, 1.5)],
        [.named("tab", KeyMap.tab, 1.4)] + letters("qwertyuiop") + [.char("[", "{", 0x2F), .char("]", "}", 0x30), .char("\\", "|", 0x31)],
        [.named("caps", 0x39, 1.7)] + letters("asdfghjkl") + [.char(";", ":", 0x33), .char("'", "\"", 0x34), .symbol("return", KeyMap.returnKey, 1.8)],
        [.sticky("⇧", KeyMap.leftShift, 2)] + letters("zxcvbnm") + [.char(",", "<", 0x36), .char(".", ">", 0x37), .char("/", "?", 0x38), .symbol("arrow.up", KeyMap.up, 1), .named("↖", KeyMap.home, 1), .named("↘", KeyMap.end, 1)],
        [.sticky("⌃", KeyMap.leftControl, 1.2), .sticky("⌥", KeyMap.leftOption, 1.2), .sticky("⌘", KeyMap.leftCommand, 1.5), .named("空格", KeyMap.space, 5),
         .symbol("arrow.left", KeyMap.left, 1), .symbol("arrow.down", KeyMap.down, 1), .symbol("arrow.right", KeyMap.right, 1), .named("⇞", KeyMap.pageUp, 1), .named("⇟", KeyMap.pageDown, 1)],
    ]

    private static let digits: [Key] = zip(["`", "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "-", "="], ["~", "!", "@", "#", "$", "%", "^", "&", "*", "(", ")", "_", "+"])
        .map { .char($0, $1, KeyMap.stroke(for: Character($0))!.usage) }

    private static let slimRows: [[Key]] = [
        [.named("esc", KeyMap.escape, 1.2)] + digits + [.symbol("delete.left", KeyMap.delete, 1.5)],
        rows[2],
        [.source(1.7)] + rows[3].dropFirst(),
        [.sticky("⇧", KeyMap.leftShift, 2)] + letters("zxcvbnm") + [.char(",", "<", 0x36), .char(".", ">", 0x37), .char("/", "?", 0x38), .symbol("arrow.up", KeyMap.up, 1.2), .named("⌦", KeyMap.forwardDelete, 1.2)],
        [.pages(1.6), .sticky("⌃", KeyMap.leftControl, 1.2), .sticky("⌥", KeyMap.leftOption, 1.2), .sticky("⌘", KeyMap.leftCommand, 1.5), .named("空格", KeyMap.space, 4.4),
         .symbol("arrow.left", KeyMap.left, 1.2), .symbol("arrow.down", KeyMap.down, 1.2), .symbol("arrow.right", KeyMap.right, 1.2), .close(1.4)],
    ]

    private static func letters(_ s: String) -> [Key] { s.map { .char(String($0), $0.uppercased(), KeyMap.stroke(for: $0)!.usage) } }
    private func width(_ k: Key) -> Double {
        switch k {
        case .char: 1
        case .named(_, _, let w), .symbol(_, _, let w), .sticky(_, _, let w), .source(let w), .pages(let w), .close(let w): w
        }
    }

    var body: some View {
        GeometryReader { g in
            let rows = slim ? Self.slimRows : Self.rows
            VStack(spacing: slim ? 4 : 5) {
                ForEach(rows.indices, id: \.self) { r in
                    let row = rows[r], unit = (g.size.width - 8 - CGFloat(row.count - 1) * 4) / row.reduce(0) { $0 + width($1) }
                    HStack(spacing: 4) { ForEach(row.indices, id: \.self) { cap(row[$0]).frame(width: unit * width(row[$0])) } }
                }
            }
            .padding(4)
        }
    }

    @ViewBuilder private func cap(_ k: Key) -> some View {
        let shifted = (model.sticky[KeyMap.leftShift] ?? .off) != .off
        switch k {
        case .char(let low, let high, let usage): KeyCap(label: shifted ? high : low, repeats: true) { model.press(usage) }
        case .named(let label, let usage, _): KeyCap(label: label, repeats: usage == KeyMap.space || usage == KeyMap.forwardDelete) { model.press(usage) }
        case .symbol(let name, let usage, _): KeyCap(symbol: name, repeats: usage != KeyMap.returnKey) { model.press(usage) }
        case .sticky(let label, let usage, _): KeyCap(label: label, state: model.sticky[usage] ?? .off) { model.cycle(usage) }
        case .source: KeyCap(label: "中/英") { model.switchInputSource() }.accessibilityLabel("切换电脑输入法")
        case .pages:
            KeyboardMenu(model: model) {
                Image(systemName: "keyboard").font(.system(size: 15, weight: .medium)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black.opacity(0.4), in: .rect(cornerRadius: 7))
            }
        case .close: KeyCap(symbol: "keyboard.chevron.compact.down") { model.closeKeyboard() }.accessibilityLabel("收起键盘")
        }
    }
}
