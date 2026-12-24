import KadaClientKit
import SwiftUI

/// Lies over the terminal while there is no connection or no shell.
struct TerminalStatus: View {
    let terminal: RemoteTerminal
    let leave: () -> Void

    var body: some View {
        switch terminal.state {
        case .open: EmptyView()
        case .connecting:
            VStack(spacing: 14) {
                ProgressView().controlSize(.large)
                Text("正在打开终端").foregroundStyle(.white.opacity(0.85))
            }
        case .locked(let why): PasswordCard(terminal: terminal, wrong: why, leave: leave)
        case .interrupted:
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("网络断开，正在重连") }
                .foregroundStyle(.white).padding(.horizontal, 14).padding(.vertical, 8).background(.black.opacity(0.7), in: .capsule)
                .overlay(Capsule().strokeBorder(.white.opacity(0.2)))
                .frame(maxHeight: .infinity, alignment: .top).padding(.top, 12).allowsHitTesting(false)
        case .ended(let why): card("terminal", why, "再开一个")
        case .failed(let why): card("exclamationmark.triangle", why, "重试")
        }
    }

    private func card(_ symbol: String, _ text: String, _ again: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: symbol).font(.system(size: 32, weight: .light)).foregroundStyle(.white.opacity(0.7))
            Text(text).foregroundStyle(.white).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("关闭", action: leave).buttonStyle(.bordered)
                Button(again) { terminal.restart() }.buttonStyle(.borderedProminent)
            }
        }
        .padding(24).modifier(TerminalCard())
    }
}

private struct TerminalCard: ViewModifier {
    func body(content: Content) -> some View {
        content.frame(maxWidth: 360)
            .background(Color(white: 0.13), in: .rect(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(.white.opacity(0.12)))
            .padding(.horizontal, 24)
    }
}

/// The computer checks its login password before it opens a terminal.
private struct PasswordCard: View {
    let terminal: RemoteTerminal
    let wrong: String?
    let leave: () -> Void
    @State private var password = ""
    @FocusState private var focused: Bool
    @Environment(\.verticalSizeClass) private var height

    /// Beside the keyboard of a phone on its side there is hardly any room.
    private var isLow: Bool { height == .compact }

    var body: some View {
        VStack(spacing: isLow ? 10 : 16) {
            if !isLow {
                Image(systemName: "lock").font(.system(size: 32, weight: .light)).foregroundStyle(.white.opacity(0.7))
                Text("输入这台电脑的登录密码").foregroundStyle(.white)
            }
            SecureField(isLow ? "这台电脑的登录密码" : "登录密码", text: $password)
                .textFieldStyle(.roundedBorder).textContentType(.password).submitLabel(.go)
                .focused($focused).onSubmit(open)
            if let wrong { Text(wrong).font(.callout).foregroundStyle(.red).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true) }
            HStack(spacing: 12) {
                Button("关闭", action: leave).buttonStyle(.bordered)
                Button("打开", action: open).buttonStyle(.borderedProminent).disabled(password.isEmpty)
            }
        }
        .padding(isLow ? 14 : 24).modifier(TerminalCard())
        .onAppear { focused = true }
    }

    private func open() {
        guard !password.isEmpty else { return }
        terminal.unlock(password)
        password = ""
    }
}

enum TerminalFont {
    static let sizes = 9.0...24.0
    static let usual = 13.0

    static func step(_ size: Double, by step: Double) -> Double { min(max(size + step, sizes.lowerBound), sizes.upperBound) }
}
