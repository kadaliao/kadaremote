import KadaClientKit
import SwiftUI

/// A shell on another computer, without its desktop.
struct TerminalWindow: View {
    let id: UUID
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var bridge: TerminalBridge?
    @State private var asksToEnd = false
    @AppStorage("terminalFontSize") private var fontSize = TerminalFont.usual

    var body: some View {
        ZStack {
            Color.black
            if let bridge {
                TerminalSurface(bridge: bridge, fontSize: fontSize).padding(.leading, 6)
                TerminalStatus(terminal: bridge.terminal) { dismiss() }
            }
        }
        .environment(\.colorScheme, .dark)
        .navigationTitle((app.store.device(id)?.title ?? "远程") + " 的终端")
        .navigationSubtitle(bridge?.terminal.title ?? "")
        .toolbar {
            ControlGroup {
                Button("缩小文字", systemImage: "textformat.size.smaller") { fontSize = TerminalFont.step(fontSize, by: -1) }.keyboardShortcut("-")
                Button("放大文字", systemImage: "textformat.size.larger") { fontSize = TerminalFont.step(fontSize, by: 1) }.keyboardShortcut("=")
            }
            Button("结束终端", systemImage: "xmark.circle") { asksToEnd = true }.disabled(bridge?.terminal.state != .open)
                .help("结束终端和里面正在运行的命令。只关窗口的话，命令会继续运行。")
        }
        .confirmationDialog("结束终端？", isPresented: $asksToEnd) {
            Button("结束终端", role: .destructive) { bridge?.terminal.end() }
        } message: { Text("里面正在运行的命令也会停止。只关窗口的话，命令会继续运行。") }
        .onAppear { if bridge == nil { bridge = TerminalBridge(app.terminal(for: id)) } }
        .onDisappear { bridge?.close(); bridge = nil }
        .onChange(of: bridge?.terminal.state) { _, now in
            guard now == .open else { return }
            bridge?.focus()
            // The main window may have given up while this went on trying.
            app.reopenSession(id)
        }
    }
}
