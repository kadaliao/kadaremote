import AppKit
import IOKit.ps
import IOKit.pwr_mgt
import KadaCore
import KadaHostKit
import ServiceManagement
import SwiftUI

/// Settings and surroundings of this Mac as a controlled computer.
@MainActor
@Observable
final class HostModel {
    let service: HostService
    private(set) var canRecord = Permissions.screenRecording
    private(set) var canControl = Permissions.accessibility
    private(set) var loginItem = SMAppService.mainApp.status == .enabled
    var error: String?

    var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "hosting")
            enabled ? service.start() : service.stop()
            reopening?.isOn = enabled
            keepAwake()
        }
    }
    var staysAwake: Bool { didSet { UserDefaults.standard.set(staysAwake, forKey: "staysAwake"); keepAwake() } }

    @ObservationIgnored private var reopening: ReopenGuard?
    @ObservationIgnored private var assertion: IOPMAssertionID = 0
    @ObservationIgnored private var activity: NSObjectProtocol?

    init(directory: URL) throws {
        let d = UserDefaults.standard
        d.register(defaults: ["hosting": true, "allowLAN": true, "trustTailnet": true, "staysAwake": !Machine.model.lowercased().contains("book")])
        var options = HostService.Options()
        options.allowLAN = d.bool(forKey: "allowLAN")
        options.trustTailnetAccount = d.bool(forKey: "trustTailnet")
        if let port = UInt16(exactly: d.integer(forKey: "port")), port > 1023 { options.port = port }
        service = try HostService(options: options, directory: directory)
        service.allowsTerminals = d.bool(forKey: "allowTerminal")
        service.allowsPorts = d.bool(forKey: "allowPorts")
        // For trying it out in a dry run.
        if d.object(forKey: "keepsTerminals") != nil { service.keepsTerminals = d.bool(forKey: "keepsTerminals") }
        enabled = d.bool(forKey: "hosting")
        staysAwake = d.bool(forKey: "staysAwake")
        if enabled { service.start() }
        if !d.bool(forKey: "dryRun") || d.bool(forKey: "reopens") { reopening = ReopenGuard(isOn: enabled) }
        Task { [weak self] in
            while let self {
                refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    var allowLAN: Bool {
        get { service.options.allowLAN }
        set { UserDefaults.standard.set(newValue, forKey: "allowLAN"); service.options.allowLAN = newValue }
    }

    var allowsTerminals: Bool {
        get { service.allowsTerminals }
        set { UserDefaults.standard.set(newValue, forKey: "allowTerminal"); service.allowsTerminals = newValue }
    }

    var allowsPorts: Bool {
        get { service.allowsPorts }
        set { UserDefaults.standard.set(newValue, forKey: "allowPorts"); service.allowsPorts = newValue }
    }

    var trustTailnet: Bool {
        get { service.options.trustTailnetAccount }
        set { UserDefaults.standard.set(newValue, forKey: "trustTailnet"); service.options.trustTailnetAccount = newValue }
    }

    var statusText: String {
        switch service.state {
        case .stopped: "远程控制已关闭"
        case .failed(let why): why
        case .running: canRecord && canControl ? "已准备好，可以从其他设备连接" : "还缺少系统权限"
        }
    }

    var isReady: Bool { service.state == .running && canRecord && canControl }

    func setLoginItem(_ on: Bool) {
        do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() } catch { self.error = "没有改成功：\(error.localizedDescription)" }
        loginItem = SMAppService.mainApp.status == .enabled
    }

    private func refresh() {
        let record = Permissions.screenRecording, control = Permissions.accessibility
        if record != canRecord { canRecord = record }
        if control != canControl { canControl = control }
        keepAwake()
    }

    /// Reachable means awake: on mains power this Mac does not idle to sleep while hosting.
    private func keepAwake() {
        let source = IOPSGetProvidingPowerSourceType(IOPSCopyPowerSourcesInfo()?.takeRetainedValue())?.takeUnretainedValue() as String?
        let wanted = enabled && staysAwake && source == kIOPMACPowerKey
        if wanted, assertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "KadaRemote 等待远程连接" as CFString, &assertion)
        } else if !wanted, assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
        // Without this, App Nap slows the listener down once the windows are closed.
        if enabled, activity == nil { activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "等待远程连接") }
        if !enabled, let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
    }

    static func openPrivacySettings(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    /// A new screen-recording permission only counts after a restart of the app.
    static func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        let bundle = Bundle.main.bundleURL
        NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { @Sendable _, _ in Task { @MainActor in NSApp.terminate(nil) } }
    }
}
