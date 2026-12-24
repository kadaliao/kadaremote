#if os(macOS)
import Foundation
import KadaCore

/// Talks to the installed Tailscale through its command line tool.
public enum TailscaleCLI {
    static let candidates = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
    ]

    public static var isInstalled: Bool { executable != nil }
    private static var executable: String? { candidates.first { FileManager.default.isExecutableFile(atPath: $0) } }

    public static func status() async -> TailscaleStatus? {
        guard let out = await run(["status", "--json"]) else { return nil }
        return try? TailscaleStatus(json: out)
    }

    public static func whois(_ address: String) async -> TailscaleWhois? {
        guard let out = await run(["whois", "--json", address]) else { return nil }
        return try? TailscaleWhois(json: out)
    }

    private static func run(_ arguments: [String]) async -> Data? {
        guard let executable else { return nil }
        return await Shell.output(executable, arguments, environment: ["TAILSCALE_BE_CLI": "1"], timeout: 4)
    }
}

enum Shell {
    static func output(_ path: String, _ arguments: [String], environment: [String: String] = [:], timeout: Double) async -> Data? {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process(), pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch { return done.resume(returning: nil) }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if process.isRunning { process.terminate() } }
                let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
                process.waitUntilExit()
                done.resume(returning: process.terminationStatus == 0 ? data : nil)
            }
        }
    }
}
#endif
