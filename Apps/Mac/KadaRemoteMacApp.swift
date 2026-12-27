import AppKit
import KadaClientKit
import KadaCore
import KadaHostKit
import SwiftUI

@main
enum Main {
    static func main() {
        LockGuard.runIfAsked()
        ReopenGuard.runIfAsked()
        ShellKeeper.runIfAsked()
        KadaRemoteMacApp.main()
    }
}

struct KadaRemoteMacApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var state: Result<Models, Error> = Result { try Models() }

    /// Both roles of the app: controlling other computers and being controlled.
    @MainActor
    final class Models {
        let app: AppModel
        let host: HostModel

        init() throws {
            // `-directory <path>` keeps test runs away from the real devices and keys.
            let folder = UserDefaults.standard.string(forKey: "directory").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? DeviceIdentity.supportDirectory
            app = try AppModel(directory: folder)
            host = try HostModel(directory: folder)
            // `-dryRun YES`: report input instead of performing it, and print how to pair.
            if UserDefaults.standard.bool(forKey: "dryRun") {
                DryRun.log = { print("dry \($0)") }
                DryRun.trace = { print("host \($0)") }
                setvbuf(stdout, nil, _IOLBF, 0)
                Task { [service = host.service] in
                    var shown = ""
                    while true {
                        if service.pairingCode != shown, !service.addresses.isEmpty {
                            shown = service.pairingCode
                            print("配对码 \(PairingCode.display(shown))\n配对链接 \(service.pairingLink.url.absoluteString)")
                        }
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
            }
        }
    }

    var body: some Scene {
        Window("KadaRemote", id: "main") {
            switch state {
            case .success(let m): MainView().environment(m.app).environment(m.host).frame(minWidth: 780, minHeight: 540).onOpenURL { m.app.open($0) }
            case .failure(let error): ContentUnavailableView("无法读取本机密钥", systemImage: "key.slash", description: Text(error.localizedDescription))
            }
        }
        .defaultSize(width: 960, height: 660)
        .commands { CommandGroup(replacing: .newItem) {} }

        WindowGroup("远程桌面", id: "desktop", for: UUID.self) { $id in
            if case .success(let m) = state, let id { DesktopWindow(id: id).environment(m.app).environment(m.host).frame(minWidth: 480, minHeight: 300) }
        }
        .defaultSize(width: 1280, height: 800)
        .restorationBehavior(.disabled)

        WindowGroup("远程终端", id: "terminal", for: UUID.self) { $id in
            if case .success(let m) = state, let id { TerminalWindow(id: id).environment(m.app).frame(minWidth: 360, minHeight: 200) }
        }
        .defaultSize(width: 860, height: 540)
        .restorationBehavior(.disabled)

        MenuBarExtra {
            if case .success(let m) = state { MenuBarContent().environment(m.app).environment(m.host) }
        } label: {
            let watched = (try? state.get()).map { !$0.host.service.sessions.isEmpty || !$0.host.service.terminals.isEmpty } ?? false
            Image(systemName: watched ? "inset.filled.rectangle.and.cursorarrow" : "rectangle.and.cursorarrow")
                .accessibilityLabel(watched ? "KadaRemote，正在被控制" : "KadaRemote")
        }
    }
}

/// Hosting goes on without windows; the Dock icon goes away with the last one.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.eventID == AEEventID(kAEOpenApplication) && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        // Nobody asked for a window then.
        if atLogin || ReopenGuard.count > 0 {
            for w in windows { w.close() }
            NSApp.setActivationPolicy(.accessory)
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated { if window?.styleMask.contains(.titled) == true, NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) } }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                if self?.windows.isEmpty == true { NSApp.setActivationPolicy(.accessory) }
            }
        }
    }

    private var windows: [NSWindow] { NSApp.windows.filter { ($0.isVisible || $0.isMiniaturized) && $0.styleMask.contains(.titled) && !($0 is NSPanel) } }
}

private struct MenuBarContent: View {
    @Environment(HostModel.self) private var host
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if host.service.sessions.isEmpty, host.service.terminals.isEmpty { Text(host.statusText) }
        ForEach(host.service.sessions) { s in
            Text("\(s.name) 正在控制这台 Mac")
            Button("断开 \(s.name)") { host.service.disconnect(s) }
        }
        ForEach(host.service.terminals) { t in
            Text("\(t.name) 打开了终端")
            Button("结束 \(t.name) 的终端") { host.service.end(t) }
        }
        if host.enabled { Text("配对码 \(PairingCode.display(host.service.pairingCode))") }
        PortsMenu()
        Divider()
        Toggle("允许远程控制这台 Mac", isOn: Binding(get: { host.enabled }, set: { host.enabled = $0 }))
        Button("打开 KadaRemote") {
            NSApp.setActivationPolicy(.regular)
            openWindow(id: "main")
            NSApp.activate()
        }
        Divider()
        Button("退出") { NSApp.terminate(nil) }
    }
}
