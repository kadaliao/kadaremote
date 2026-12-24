import KadaClientKit
import KadaCore
import SwiftUI

struct StatusChip: View {
    let state: Reachability

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(state.isOnline ? Color.green : .secondary).frame(width: 7, height: 7)
            Text(state.label).font(.caption.weight(.medium))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.6), in: .capsule)
        .accessibilityElement(children: .combine)
    }
}

/// Whether the connection is direct or goes through a relay.
struct RouteBadge: View {
    let route: Route

    var body: some View {
        Label(route.title, systemImage: route.kind == .relay ? "arrow.triangle.branch" : "arrow.left.and.right")
            .labelStyle(.titleAndIcon).imageScale(.small)
            .foregroundStyle(route.kind == .relay ? .orange : .green)
            .accessibilityLabel(route.detail)
    }
}

/// The computer's last picture, or a drawn stand-in before there is one.
struct ScreenPreview: View {
    let image: CGImage?
    var dimmed = false

    var body: some View {
        // The picture is an overlay so that its own size never widens the page.
        LinearGradient(colors: [Color(red: 0.20, green: 0.36, blue: 0.86), Color(red: 0.10, green: 0.16, blue: 0.42)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .aspectRatio(16 / 10, contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "desktopcomputer").font(.system(size: 44, weight: .light)).foregroundStyle(.white.opacity(0.7))
                }
            }
            .overlay { if dimmed { Color.black.opacity(0.45) } }
            .clipped()
            .contentShape(.rect)
    }
}

struct AppIconImage: View {
    let data: Data

    var body: some View {
        #if os(iOS)
        if let image = UIImage(data: data) { Image(uiImage: image).resizable() } else { fallback }
        #else
        if let image = NSImage(data: data) { Image(nsImage: image).resizable() } else { fallback }
        #endif
    }

    private var fallback: some View { Image(systemName: "app.dashed").resizable().foregroundStyle(.secondary) }
}

/// Asks for the eight-character pairing code.
struct PairingCodeView: View {
    let name: String
    let attemptsLeft: Int?
    let submit: (String) -> Void
    let cancel: () -> Void
    @State private var code = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "lock.laptopcomputer").font(.system(size: 40, weight: .light)).foregroundStyle(.tint).padding(.top, 8)
            VStack(spacing: 6) {
                Text("输入配对码").font(.title3.weight(.semibold))
                Text("在“\(name)”上打开 KadaRemote，“本机”页里有 8 位配对码。只需要输入这一次。")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("K7PM 2QXR", text: $code)
                .font(.system(size: 30, weight: .medium, design: .monospaced))
                .multilineTextAlignment(.center)
                .textFieldStyle(.plain)
                .focused($focused)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                .keyboardType(.asciiCapable)
                #endif
                .padding(.vertical, 12)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 14))
                .onChange(of: code) { _, new in
                    let clean = PairingCode.normalize(new)
                    let shown = clean.count > 4 ? "\(clean.prefix(4)) \(clean.dropFirst(4))" : clean
                    if shown != new { code = shown }
                    if clean.count == PairingCode.length { submit(clean) }
                }
            if let attemptsLeft {
                Text(attemptsLeft > 0 ? "配对码不对，还可以试 \(attemptsLeft) 次" : "配对码不对。电脑上的配对码已经更换，请一分钟后用新的再试。")
                    .font(.footnote).foregroundStyle(.red)
            }
            Button("取消", role: .cancel, action: cancel).buttonStyle(.borderless)
        }
        .padding(24)
        .frame(maxWidth: 420)
        .onAppear { focused = true }
        .onChange(of: attemptsLeft) { code = "" }
    }
}

struct TransferRow: View {
    let transfer: Transfer
    let retry: () -> Void
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: transfer.direction == .up ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                .font(.title3).foregroundStyle(transfer.direction == .up ? Color.accentColor : .green)
            VStack(alignment: .leading, spacing: 4) {
                Text(transfer.name).lineLimit(1).truncationMode(.middle)
                if transfer.state == .running { ProgressView(value: transfer.fraction).progressViewStyle(.linear) }
                Text(detail).font(.caption).foregroundStyle(isFailed ? .red : .secondary)
            }
            Spacer(minLength: 0)
            if isFailed { Button("重试", action: retry).buttonStyle(.borderless) }
            if transfer.state != .done {
                Button(action: cancel) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.borderless).accessibilityLabel("取消传输")
            }
        }
    }

    private var isFailed: Bool { if case .failed = transfer.state { true } else { false } }

    private var detail: String {
        let size = ByteCountFormatter.string(fromByteCount: transfer.size, countStyle: .file)
        switch transfer.state {
        case .waiting: return "等待中"
        case .running: return "\(ByteCountFormatter.string(fromByteCount: transfer.moved, countStyle: .file)) / \(size)"
        case .done: return transfer.direction == .up ? "已放到电脑的“下载”文件夹，\(size)" : "已下载，\(size)"
        case .failed(let why): return why
        }
    }
}

/// Icon and title for filled buttons. A plain `Label` inside a list gets its icon
/// tinted, which hides it on a tinted button.
struct ButtonLabel: View {
    let title: String
    let symbol: String

    var body: some View {
        HStack(spacing: 7) { Image(systemName: symbol).foregroundStyle(.white); Text(title) }
    }
}

/// Icon over caption, the building block of the action rows.
struct ActionTile: View {
    let title: String
    let symbol: String
    var active = false

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 19, weight: .regular)).frame(height: 24)
            Text(title).font(.caption).lineLimit(1).minimumScaleFactor(0.8)
        }
        .foregroundStyle(active ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        .frame(maxWidth: .infinity, minHeight: 56)
        .contentShape(.rect)
    }
}
