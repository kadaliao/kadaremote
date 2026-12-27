import CoreImage.CIFilterBuiltins
import KadaCore
import KadaHostKit
import SwiftUI

/// Everything about this Mac being controlled.
struct ThisMacView: View {
    @Environment(HostModel.self) private var host
    @State private var copied = false

    private var service: HostService { host.service }

    var body: some View {
        @Bindable var host = host
        Form {
            Section {
                Toggle(isOn: $host.enabled) {
                    HStack(spacing: 12) {
                        Image(systemName: host.isReady ? "checkmark.circle.fill" : host.enabled ? "exclamationmark.circle.fill" : "minus.circle.fill")
                            .font(.title2).foregroundStyle(host.isReady ? .green : host.enabled ? .orange : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("允许远程控制这台 Mac").font(.headline)
                            Text(host.statusText).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.switch)
            }
            if !host.canRecord || !host.canControl { permissions }
            if !service.sessions.isEmpty { active }
            if !service.terminals.isEmpty { terminals }
            if host.allowsPorts, !service.mappings.isEmpty { mappings }
            if host.enabled { pairing }
            if !service.trusted.isEmpty { trusted }
            Section("选项") {
                Toggle(isOn: $host.trustTailnet) {
                    Text("同一个 Tailscale 账号的设备不用配对码")
                    Text(tailscaleText)
                }
                Toggle(isOn: $host.allowLAN) {
                    Text("允许局域网设备连接")
                    Text("关闭后只能通过 Tailscale 连接。")
                }
                Toggle(isOn: $host.allowsTerminals) {
                    Text("允许打开终端")
                    Text("上面列出的设备不进桌面就能在这台 Mac 上运行命令，锁屏时也能用。每次打开都要输入这台 Mac 的登录密码。")
                }
                Toggle(isOn: $host.allowsPorts) {
                    Text("允许端口映射")
                    Text("上面列出的设备可以在自己的 localhost 上打开这台 Mac 的端口，包括只对本机开放的，例如开发服务和数据库。锁屏时也能用，不用输密码。")
                }
                Toggle(isOn: $host.staysAwake) {
                    Text("接通电源时不自动睡眠")
                    Text("Mac 睡着以后就连不上了。屏幕仍然会正常关闭。")
                }
                Toggle("登录时自动打开", isOn: Binding(get: { host.loginItem }, set: { host.setLoginItem($0) }))
            }
        }
        .formStyle(.grouped)
        .navigationTitle("本机")
        .alert("提示", isPresented: Binding(get: { host.error != nil }, set: { if !$0 { host.error = nil } })) { Button("好") {} } message: { Text(host.error ?? "") }
    }

    private var tailscaleText: String {
        guard let t = service.tailscale else { return TailscaleCLI.isInstalled ? "Tailscale 没有响应。" : "这台 Mac 没有安装 Tailscale，不在同一个局域网时会连不上。" }
        guard t.running else { return "Tailscale 没有连接，不在同一个局域网时会连不上。" }
        return "已连接，本机地址 \(t.selfAddresses.first ?? "")。"
    }

    private var permissions: some View {
        Section("需要的系统权限") {
            permission("录屏与系统录音", "把屏幕画面和声音传给对方", host.canRecord, "Privacy_ScreenCapture") { Permissions.requestScreenRecording() }
            permission("辅助功能", "执行对方的鼠标和键盘操作", host.canControl, "Privacy_Accessibility") { Permissions.requestAccessibility() }
            if !host.canRecord {
                HStack {
                    Text("打开录屏权限以后，需要重新打开 KadaRemote 才会生效。").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("重新打开") { HostModel.relaunch() }
                }
            }
        }
    }

    private func permission(_ name: String, _ why: String, _ granted: Bool, _ pane: String, _ request: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle.dashed").foregroundStyle(granted ? .green : .orange).font(.title3)
            VStack(alignment: .leading, spacing: 2) { Text(name); Text(why).font(.callout).foregroundStyle(.secondary) }
            Spacer()
            if !granted { Button("去打开") { request(); HostModel.openPrivacySettings(pane) } }
        }
    }

    private var active: some View {
        Section("正在控制这台 Mac") {
            ForEach(service.sessions) { s in
                HStack {
                    Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(.green)
                    Text(s.name)
                    Text(s.since, style: .relative).foregroundStyle(.secondary).monospacedDigit()
                    Spacer()
                    Button("断开") { service.disconnect(s) }
                }
            }
        }
    }

    private var terminals: some View {
        Section {
            ForEach(service.terminals) { t in
                HStack {
                    Image(systemName: "terminal").foregroundStyle(.green)
                    Text(t.name)
                    Text(t.since, style: .relative).foregroundStyle(.secondary).monospacedDigit()
                    Spacer()
                    Button("结束") { service.end(t) }
                }
            }
        } header: { Text("在这台 Mac 上打开的终端") } footer: { Text("对方离开，或者 KadaRemote 退出、更新，终端里的命令都会继续运行。空闲的终端一天没人回来才会自动结束。") }
    }

    private var mappings: some View {
        Section("正在映射这台 Mac 的端口") {
            ForEach(service.mappings) { m in
                HStack {
                    Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(.green)
                    Text(m.name)
                    Text(m.since, style: .relative).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
    }

    private var pairing: some View {
        Section {
            HStack(alignment: .center, spacing: 24) {
                QRCode(text: service.pairingLink.url.absoluteString).frame(width: 148, height: 148)
                VStack(alignment: .leading, spacing: 10) {
                    Text("用手机上的 KadaRemote 扫码，或者在另一台设备上输入配对码。").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text(PairingCode.display(service.pairingCode))
                        .font(.system(size: 32, weight: .semibold, design: .monospaced)).textSelection(.enabled).accessibilityLabel("配对码")
                    HStack(spacing: 10) {
                        Button("换一个") { service.rotatePairingCode() }
                        Button(copied ? "已复制" : "复制配对链接") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(service.pairingLink.url.absoluteString, forType: .string)
                            copied = true
                            Task { try? await Task.sleep(for: .seconds(2)); copied = false }
                        }
                        Text("\(service.pairingCodeExpires, style: .timer) 后更换").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            .padding(.vertical, 6)
            LabeledContent("地址") { Text(service.addresses.joined(separator: "\n")).textSelection(.enabled).multilineTextAlignment(.trailing) }
            LabeledContent("身份指纹") { Text(service.fingerprint).font(.body.monospaced()).textSelection(.enabled) }
        } header: { Text("添加新设备") }
    }

    private var trusted: some View {
        Section {
            ForEach(service.trusted) { d in
                HStack {
                    Image(systemName: d.model.lowercased().contains("phone") ? "iphone" : d.model.lowercased().contains("pad") ? "ipad" : "desktopcomputer").frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(d.name)
                        Text("\(d.origin == .code ? "用配对码添加" : "同一个 Tailscale 账号")，上次连接 \(d.lastSeen.formatted(.relative(presentation: .named)))").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("移除") { service.forget(d) }
                }
            }
        } header: { Text("可以直接连接的设备") }
    }
}

private struct QRCode: View {
    let text: String

    var body: some View {
        if let image { Image(decorative: image, scale: 1).resizable().interpolation(.none).padding(8).background(.white, in: .rect(cornerRadius: 10)).accessibilityLabel("配对二维码") }
    }

    private var image: CGImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        return f.outputImage.flatMap { CIContext().createCGImage($0, from: $0.extent) }
    }
}
