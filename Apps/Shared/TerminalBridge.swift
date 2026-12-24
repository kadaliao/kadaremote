import KadaClientKit
import SwiftTerm
import SwiftUI

/// Connects SwiftTerm's view, which draws and reads keys, with a shell on another computer.
@MainActor
@Observable
final class TerminalBridge: NSObject {
    let terminal: RemoteTerminal
    /// The next letter counts as pressed together with ⌃.
    private(set) var control = false
    @ObservationIgnored private weak var pad: TerminalPad?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var showsOld = false
    @ObservationIgnored private var resetting: (any NSObjectProtocol)?

    init(_ terminal: RemoteTerminal) { self.terminal = terminal }

    func makePad(fontSize: Double) -> TerminalPad {
        let pad = TerminalPad(frame: CGRect(x: 0, y: 0, width: 640, height: 400))
        self.pad = pad
        pad.terminalDelegate = self
        pad.nativeBackgroundColor = .black
        pad.nativeForegroundColor = PlatformColor(white: 0.92, alpha: 1)
        pad.installColors(Self.palette)
        setFont(fontSize)
        pad.getTerminal().changeScrollback(5000)
        // A blinking one redraws all the time, even when nothing happens.
        pad.getTerminal().setCursorStyle(.steadyBlock)
        pad.onSize = { [weak self] columns, rows in self?.sized(columns, rows) }
        terminal.onOutput = { [weak self] data, old in self?.show(data, old) }
        // Reset, and forget what has scrolled away.
        terminal.onReset = { [weak self] in self?.show(Data("\u{1b}c\u{1b}[3J".utf8), true) }
        #if os(iOS)
        pad.layer.backgroundColor = UIColor.black.cgColor
        // This app has a key bar of its own, which stays when the keyboard is away.
        pad.inputAccessoryView = nil
        pad.keyboardAppearance = .dark
        resetting = NotificationCenter.default.addObserver(forName: .terminalViewControlModifierReset, object: pad, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.control = false }
        }
        #endif
        return pad
    }

    /// The sixteen named colours. The usual blue can hardly be read on black.
    private static let palette: [SwiftTerm.Color] = [
        0x26282B, 0xFF6B60, 0x7AD97A, 0xE8C95A, 0x6EA8FE, 0xD590F0, 0x5FD3D8, 0xD8D8D8,
        0x7D8087, 0xFF8D85, 0xA0EBA0, 0xF6DE85, 0x9CC4FF, 0xE5B3F8, 0x90E6EA, 0xFFFFFF,
    ].map { (rgb: UInt32) in
        func part(_ shift: UInt32) -> UInt16 { UInt16(rgb >> shift & 0xFF) * 257 }
        return SwiftTerm.Color(red: part(16), green: part(8), blue: part(0))
    }

    func close() {
        if let resetting { NotificationCenter.default.removeObserver(resetting) }
        #if os(iOS)
        // Its display link would keep it alive.
        pad?.updateUiClosed()
        #endif
        terminal.close()
    }

    private func sized(_ columns: Int, _ rows: Int) {
        guard columns > 1, rows > 1 else { return }
        if started { terminal.resize(columns: columns, rows: rows) } else {
            started = true
            terminal.start(columns: columns, rows: rows)
        }
    }

    private func show(_ data: Data, _ old: Bool) {
        showsOld = old
        pad?.feed(byteArray: [UInt8](data)[...])
        showsOld = false
    }

    func setFont(_ size: Double) {
        guard let pad, pad.font.pointSize != size else { return }
        pad.font = .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    // MARK: Keys

    func press(_ bytes: [UInt8]) { pad?.send(bytes) }

    enum Arrow: UInt8 { case up = 0x41, down, right, left }

    func press(_ arrow: Arrow) { press([0x1B, pad?.getTerminal().applicationCursor == true ? 0x4F : 0x5B, arrow.rawValue]) }

    func paste() { pad?.paste(self) }

    func focus() {
        #if os(iOS)
        _ = pad?.becomeFirstResponder()
        #else
        pad?.window?.makeFirstResponder(pad)
        #endif
    }

    #if os(iOS)
    func toggleControl() {
        control.toggle()
        pad?.controlModifier = control
    }

    func toggleKeyboard() { if pad?.isFirstResponder == true { _ = pad?.resignFirstResponder() } else { focus() } }
    #endif
}

extension TerminalBridge: @preconcurrency TerminalViewDelegate {
    /// Both what is typed and the answers to questions a program asks the terminal.
    func send(source: TerminalView, data: ArraySlice<UInt8>) { if !showsOld { terminal.send(Data(data)) } }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) { terminal.title = title }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    /// Programs may put something on this device's clipboard, but not read it.
    func clipboardCopy(source: TerminalView, content: Data) {
        guard !showsOld, let text = String(data: content, encoding: .utf8) else { return }
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    /// What a link leads to is up to the other computer, so only web pages.
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()) else { return }
        #if os(iOS)
        UIApplication.shared.open(url)
        #else
        NSWorkspace.shared.open(url)
        #endif
    }
}

/// Reports how many characters fit once it has its place in a window.
final class TerminalPad: TerminalView {
    var onSize: ((_ columns: Int, _ rows: Int) -> Void)?

    private func report() {
        guard window != nil, bounds.width > 20, bounds.height > 20 else { return }
        onSize?(getTerminal().cols, getTerminal().rows)
    }

    #if os(iOS)
    override func layoutSubviews() {
        super.layoutSubviews()
        report()
    }

    /// Commands are typed in Latin letters, so that keyboard comes up first; the globe key still leads to the others.
    override var textInputMode: UITextInputMode? {
        UITextInputMode.activeInputModes.first { $0.primaryLanguage?.hasPrefix("en") == true } ?? super.textInputMode
    }
    #else
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        report()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        report()
    }
    #endif
}

#if os(iOS)
private typealias PlatformColor = UIColor

struct TerminalSurface: UIViewRepresentable {
    let bridge: TerminalBridge
    let fontSize: Double

    func makeUIView(context: Context) -> TerminalPad { bridge.makePad(fontSize: fontSize) }
    func updateUIView(_ pad: TerminalPad, context: Context) { bridge.setFont(fontSize) }
}
#else
private typealias PlatformColor = NSColor

struct TerminalSurface: NSViewRepresentable {
    let bridge: TerminalBridge
    let fontSize: Double

    func makeNSView(context: Context) -> TerminalPad { bridge.makePad(fontSize: fontSize) }
    func updateNSView(_ pad: TerminalPad, context: Context) { bridge.setFont(fontSize) }
}
#endif
