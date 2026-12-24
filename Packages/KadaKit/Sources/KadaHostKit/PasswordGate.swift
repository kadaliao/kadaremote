#if os(macOS)
import Foundation
import KadaCore
import OpenDirectory

/// Asks for the login password of this Mac before a terminal opens, as the lock screen
/// does before the desktop. Slows down guessing, whichever device it comes from: a new
/// identity is easily made.
@MainActor
final class PasswordGate {
    typealias Check = @Sendable (_ password: String) async throws -> Bool

    private let check: Check
    private var wrong = 0
    private var blockedUntil = Date.distantPast
    private var checking = false

    static let attempts = 5
    static let firstBlock: TimeInterval = 60
    static let longestBlock: TimeInterval = 3600

    init(check: @escaping Check = PasswordGate.isLoginPassword) { self.check = check }

    /// Why no password is taken at the moment.
    var blocked: String? {
        let left = blockedUntil.timeIntervalSinceNow
        return left > 0 ? "输错的次数太多，请等 \(Int((left / 60).rounded(.up))) 分钟再试" : nil
    }

    /// Nil if the password is right, otherwise what to tell the user.
    func refusal(of password: String) async throws -> String? {
        if let blocked { return blocked }
        guard !password.isEmpty else { return "请输入密码" }
        // One at a time, or many could be tried before the first is counted.
        guard !checking else { return "正在核对另一个密码，请再试一次" }
        checking = true
        defer { checking = false }
        if try await check(password) {
            wrong = 0
            return nil
        }
        wrong += 1
        guard wrong >= Self.attempts else { return "密码不对" }
        blockedUntil = .now + min(Self.firstBlock * pow(2, Double(wrong - Self.attempts)), Self.longestBlock)
        return blocked
    }

    /// Whether this is the password of the user this app runs as.
    @Sendable static func isLoginPassword(_ password: String) async throws -> Bool {
        try await Task.detached {
            guard let name = getpwuid(getuid())?.pointee.pw_name.map({ String(cString: $0) }) else { throw HostError("查不到这台电脑的用户") }
            do {
                let node = try ODNode(session: .default(), type: ODNodeType(kODNodeTypeAuthentication))
                try node.record(withRecordType: kODRecordTypeUsers, name: name, attributes: nil).verifyPassword(password)
                return true
            } catch let error as NSError {
                if error.domain == ODFrameworkErrorDomain, error.code == Int(kODErrorCredentialsInvalid.rawValue) { return false }
                throw HostError("电脑核对不了密码：\(error.localizedDescription)")
            }
        }.value
    }
}
#endif
