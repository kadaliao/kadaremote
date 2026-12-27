import AppKit
import KadaClientKit
import KadaCore
import KadaHostKit

let usage = """
kadactl host [--port N] [--tailnet-only] [--no-account-trust] [--terminal] [--ports] [--dry-run] [--keep-terminals] [--dir PATH]
    在前台运行被控端，打印配对码。--terminal 允许打开终端，--ports 允许端口映射。
    --dry-run 时终端随它一起结束，除非加上 --keep-terminals。
kadactl probe ADDRESS [--port N] [--code CODE] [--seconds N] [--loss PERCENT] [--quality saver|standard|high|original]
              [--fit WxH] [--virtual WxH[+]] [--shield] [--lock] [--then main|physical|WxH[+]] [--action NAME] [--fps N] [--shot FILE] [--wiggle] [--rotate] [--dir PATH]
    以控制端身份连接，测量帧率、延迟和丢包恢复。--loss 会随机丢弃收到的包。
    --virtual 的尺寸后面加 + 是扩展屏；--then 在中途换一块屏幕；--shield 打开隐私屏。
kadactl ports ADDRESS [REMOTE …] [--port N] [--code CODE] [--dir PATH]
    把那台电脑的端口映射到本机的 localhost，直到按 ⌃C。不写端口就自动映射正在运行的开发服务。
kadactl touch X Y [X Y …] [--pid N] [--reach POINTS]
    说明手指点在、滑过这些位置时会发生什么，不会真的点。
kadactl status
    检查权限、Tailscale 和显示器。
"""

@MainActor var arguments = Array(CommandLine.arguments.dropFirst())
@MainActor var hostService: HostService?

@MainActor func option(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    defer { arguments.removeSubrange(i...i + 1) }
    return arguments[i + 1]
}
@MainActor func flag(_ name: String) -> Bool {
    guard let i = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: i)
    return true
}

@MainActor func runHost() throws {
    var options = HostService.Options()
    if let p = option("--port").flatMap(UInt16.init) { options.port = p }
    options.allowLAN = !flag("--tailnet-only")
    options.trustTailnetAccount = !flag("--no-account-trust")
    let directory = option("--dir").map { URL(fileURLWithPath: $0) } ?? DeviceIdentity.supportDirectory, terminals = flag("--terminal"), ports = flag("--ports"), keeps = flag("--keep-terminals")
    if flag("--dry-run") { DryRun.log = { print("dry \(Date.now.formatted(.dateTime.minute().second().secondFraction(.fractional(3)))) \($0)") } }
    DryRun.trace = { print("host \(Date.now.formatted(.dateTime.hour().minute().second().secondFraction(.fractional(3)))) \($0)") }
    let host = try HostService(options: options, directory: directory)
    hostService = host
    host.allowsTerminals = terminals
    host.allowsPorts = ports
    if keeps { host.keepsTerminals = true }
    host.start()
    if case .failed(let why) = host.state { print("启动失败：\(why)"); exit(1) }
    print("录屏权限 \(Permissions.screenRecording ? "有" : "没有")，辅助功能权限 \(Permissions.accessibility ? "有" : "没有")")
    _ = Task {
        var shown = "", lines: [String: StreamStats] = [:]
        while true {
            if host.pairingCode != shown {
                shown = host.pairingCode
                print("\(host.me.name)  端口 \(options.port)  配对码 \(PairingCode.display(shown))  地址 \(host.addresses.joined(separator: ", "))")
                print("配对链接 \(host.pairingLink.url.absoluteString)")
            }
            if case .failed(let why) = host.state { print("已停止：\(why)"); exit(1) }
            for (name, s) in host.stats() where lines[name] != s {
                lines[name] = s
                print("[\(name)] \(s.width)x\(s.height) \(s.fps)fps \(s.kbps)/\(s.targetKbps)kbps rtt \(s.rtt)ms loss \(Double(s.lossPermille) / 10)% fec \(Int(s.redundancy * 100))% key \(s.keyframes) ltr \(s.recoveries)")
            }
            try await Task.sleep(for: .seconds(1))
        }
    }
}

@MainActor func runProbe(_ address: String) async throws {
    let port = option("--port").flatMap(UInt16.init) ?? Wire.defaultPort
    let code = option("--code"), seconds = option("--seconds").flatMap(Double.init) ?? 8
    MediaReceiver.simulatedLoss = (option("--loss").flatMap(Double.init) ?? 0) / 100
    let quality = option("--quality").flatMap(QualityLevel.init) ?? .high
    let fps = option("--fps").flatMap(Int.init) ?? 60
    let shot = option("--shot"), wiggle = flag("--wiggle")
    let fit = option("--fit")?.split(separator: "x").compactMap { Int($0) }
    let directory = option("--dir").map { URL(fileURLWithPath: $0) } ?? URL.temporaryDirectory.appending(path: "kadactl-probe")
    let store = DeviceStore(directory: directory)
    let device = store.add(SavedDevice(name: address, addresses: [address], port: port))
    let shield = flag("--shield"), lock = flag("--lock"), wanted = option("--virtual").flatMap(virtualDisplay), then = option("--then")
    store.update(device.id) { $0.preferences.quality = quality; $0.preferences.fps = fps; $0.preferences.shield = shield; $0.preferences.lockAfter = lock }
    let session = RemoteSession(device: store.device(device.id)!, store: store, identity: try .loadOrCreate(in: directory),
                                me: .init(name: "kadactl", model: Machine.model), code: code)
    if flag("--audio") {
        nonisolated(unsafe) var frames = 0, peak: Float = 0, crossings = 0, last: Float = 0
        AudioProbe.onSamples = { samples in
            for i in stride(from: 0, to: samples.count, by: 2) {
                let v = samples[i]
                peak = max(peak, abs(v))
                if v > 0, last <= 0 { crossings += 1 }
                last = v
            }
            frames += samples.count / 2
            if frames >= 48_000 {
                print("声音：1 秒，峰值 \(String(format: "%.3f", peak))，约 \(crossings * 48_000 / frames) Hz")
                (frames, peak, crossings) = (0, 0, 0)
            }
        }
    }
    session.onClipboard = { kind, data in print("收到剪贴板 \(kind) \(kind == .text ? String(decoding: data, as: UTF8.self) : "\(data.count) 字节")") }
    let began = MonoClock.micros()
    func ms() -> Int { Int((MonoClock.micros() - began) / 1000) }
    session.enterDesktop(selection: fit.map { .fitted(width: $0[0], height: $0[1]) } ?? wanted ?? .main)
    while session.stream != .live {
        if case .needsCode(let left) = session.link { print("需要配对码（剩余 \(left ?? 5) 次）"); exit(2) }
        if case .failed(let why) = session.link { print("失败：\(why)"); exit(1) }
        if let notice = session.notice { print("提示：\(notice)"); exit(1) }
        if ms() > 20_000 { print("20 秒内没有画面 link=\(session.link) stream=\(session.stream)"); exit(1) }
        try await Task.sleep(for: .milliseconds(5))
    }
    print("首帧 \(ms())ms  \(Int(session.videoSize.width))x\(Int(session.videoSize.height))  显示器 \(describe(session.displays, session.currentDisplay))  隐私屏 \(session.shielded)")
    if let text = option("--clip") { session.sendClipboard(.text, Data(text.utf8)) }
    // --refit 1046x320,1046x562: ask for these sizes in quick succession, half a second apart.
    let every = option("--every").flatMap(Double.init) ?? 0.5
    if let sizes = option("--refit") {
        for s in sizes.split(separator: ",").map({ $0.split(separator: "x").compactMap { Int($0) } }) {
            session.show(.fitted(width: s[0], height: s[1]))
            try await Task.sleep(for: .seconds(every))
        }
    }
    if let action = option("--action").flatMap(SystemAction.init) {
        try await Task.sleep(for: .seconds(1))
        session.perform(action)
    }
    var angle = 0.0
    let end = MonoClock.micros() + UInt64(seconds * 1e6), rotate = flag("--rotate")
    var rotated = false
    var last = SessionStats()
    while MonoClock.micros() < end {
        if rotate, let fit, !rotated, MonoClock.micros() > end - UInt64(seconds * 5e5) {
            rotated = true
            print("旋转")
            session.show(.fitted(width: fit[1], height: fit[0]))
        }
        if let then, !rotated, MonoClock.micros() > end - UInt64(seconds * 5e5) {
            rotated = true
            let physical = session.displays.first { !$0.isVirtual }.map { DisplaySelection.physical($0.id) }
            session.show(then == "physical" ? physical ?? .main : virtualDisplay(then) ?? .main)
            try await Task.sleep(for: .seconds(2.5))
            print("换成 \(then)：\(describe(session.displays, session.currentDisplay))")
        }
        if wiggle { angle += 0.15; session.send(.move(UnitPoint2D(x: 0.5 + 0.1 * cos(angle), y: 0.5 + 0.1 * sin(angle)))) }
        if session.stats != last {
            last = session.stats
            print("\(last.fps)fps \(last.kbps)kbps 延迟 \(last.latency)ms rtt \(last.rtt)ms 丢包 \(Double(last.lossPermille) / 10)% \(last.width)x\(last.height) \(session.stream)")
        }
        try await Task.sleep(for: .milliseconds(16))
    }
    func save(_ path: String) throws {
        guard let image = session.surface.snapshot(maxWidth: 1600) else { return }
        try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
    // Typed, photographed, then deleted again: once as text, once as key strokes.
    if let sample = option("--type"), let shot {
        for asKeys in [false, true] {
            if asKeys { for c in sample { if let k = KeyMap.stroke(for: c) { session.chord(k.shift ? [KeyMap.leftShift] : [], k.usage) } } } else { session.type(sample) }
            try await Task.sleep(for: .milliseconds(1200))
            try save(shot + (asKeys ? ".keys.png" : ".text.png"))
            for _ in sample { session.chord([], KeyMap.delete) }
            try await Task.sleep(for: .milliseconds(800))
        }
    }
    if let shot { try save(shot) }
    if let notice = session.notice { print("提示：\(notice)") }
    print("光标 \(session.cursorShape.map { "\($0.width)x\($0.height)" } ?? "无")，电脑 \(session.info?.name ?? "?")，应用 \(session.apps.count) 个")
    session.close()
    try await Task.sleep(for: .milliseconds(600))
    exit(0)
}

@MainActor func runPorts(_ address: String) async throws {
    let port = option("--port").flatMap(UInt16.init) ?? Wire.defaultPort, code = option("--code")
    let directory = option("--dir").map { URL(fileURLWithPath: $0) } ?? DeviceIdentity.supportDirectory.appending(path: "kadactl")
    let store = DeviceStore(directory: directory), identity = try DeviceIdentity.loadOrCreate(in: directory)
    let me = PeerDescription(name: "kadactl", model: Machine.model)
    let device = store.add(SavedDevice(name: address, addresses: [address], port: port))
    if device.key == nil || code != nil {
        let session = RemoteSession(device: device, store: store, identity: identity, me: me, code: code)
        session.open()
        while session.link != .connected {
            if case .needsCode = session.link { print("需要配对码：加上 --code"); exit(2) }
            if case .failed(let why) = session.link { print("失败：\(why)"); exit(1) }
            try await Task.sleep(for: .milliseconds(20))
        }
        session.close()
    }
    let wanted = arguments.compactMap(Int.init)
    store.update(device.id) { d in
        var choices = PortChoices()
        choices.automatic = wanted.isEmpty
        for p in wanted { choices.single[p] = true }
        d.ports = choices
    }
    let mapper = PortMapper(deviceID: device.id, store: store, identity: identity, me: me)
    mapper.start()
    var shown: [PortMapper.Entry] = [], state = PortMapper.State.off
    while true {
        if mapper.state != state {
            state = mapper.state
            switch state {
            case .off, .connecting: print("正在连接")
            case .open: print("已连接")
            case .refused(let why): print(why)
            case .unreachable: print("连不上这台电脑，会继续重试")
            case .failed(let why): print("失败：\(why)"); exit(1)
            }
        }
        let now = mapper.entries.filter { $0.local != nil }
        if now != shown {
            for e in shown where !now.contains(where: { $0.port == e.port && $0.local == e.local }) { print("撤掉 \(e.address ?? "")") }
            for e in now where !shown.contains(where: { $0.port == e.port && $0.local == e.local }) {
                print("http://\(e.address ?? "") → \(e.port)  \(e.listening?.program ?? "")  \(e.listening?.folder ?? "")")
            }
            shown = now
        }
        try await Task.sleep(for: .milliseconds(100))
    }
}

/// `1440x900` or, standing beside the others, `1440x900+`.
func virtualDisplay(_ text: String) -> DisplaySelection? {
    let n = text.filter { $0 != "+" }.split(separator: "x").compactMap { Int($0) }
    return n.count == 2 ? .virtual(width: n[0], height: n[1], extends: text.hasSuffix("+")) : nil
}

func describe(_ displays: [DisplayInfo], _ current: UInt32) -> String {
    displays.map { "\($0.id == current ? "▶" : "")\($0.name) \($0.width)x\($0.height)\($0.isMain ? " 主屏" : "")" }.joined(separator: "，")
}

func activeDisplays() -> [(id: CGDirectDisplayID, bounds: CGRect, main: Bool)] {
    var count: UInt32 = 0
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    CGGetActiveDisplayList(16, &ids, &count)
    return ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0), CGDisplayIsMain($0) != 0) }
}

@MainActor func runStatus() async {
    for i in activeDisplays() { print("显示器 \(i.id)  \(Int(i.bounds.width))x\(Int(i.bounds.height)) @ \(Int(i.bounds.minX)),\(Int(i.bounds.minY))\(i.main ? "  主屏" : "")") }
    print("录屏权限：\(Permissions.screenRecording)  辅助功能：\(Permissions.accessibility)")
    if let s = await TailscaleCLI.status() {
        print("Tailscale：\(s.running ? "运行中" : "未运行")  本机 \(s.selfDNSName) \(s.selfAddresses.first ?? "")  其他设备 \(s.peers.count) 台，在线 \(s.peers.filter(\.online).count) 台")
    } else {
        print("Tailscale：\(TailscaleCLI.isInstalled ? "没有响应" : "没有安装")")
    }
    exit(0)
}

@main
struct Main {
    @MainActor static func main() {
        LockGuard.runIfAsked()
        ShellKeeper.runIfAsked()
        setvbuf(stdout, nil, _IOLBF, 0)
        let command = arguments.isEmpty ? "" : arguments.removeFirst()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        switch command {
        case "host": do { try runHost() } catch { print(error.localizedDescription); exit(1) }
        case "probe" where !arguments.isEmpty:
            let address = arguments.removeFirst()
            Task { do { try await runProbe(address) } catch { print(error.localizedDescription); exit(1) } }
        case "ports" where !arguments.isEmpty:
            let address = arguments.removeFirst()
            Task { do { try await runPorts(address) } catch { print(error.localizedDescription); exit(1) } }
        case "status": Task { await runStatus() }
        case "touch":
            let pid = option("--pid").flatMap(pid_t.init), reach = option("--reach").flatMap(Double.init) ?? 16
            let n = arguments.compactMap(Double.init)
            Task.detached {
                for i in stride(from: 0, to: n.count - 1, by: 2) { print(TouchInspector.describe(CGPoint(x: n[i], y: n[i + 1]), reach: reach, pid: pid)) }
                exit(0)
            }
        default: print(usage); exit(command.isEmpty ? 0 : 64)
        }
        app.run()
    }
}
