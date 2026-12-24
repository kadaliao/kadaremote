#if os(macOS)
import AppKit
import CVirtualDisplay
import KadaCore

struct HostError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Lists displays and owns the one virtual display made for a viewer.
@MainActor
final class DisplayController {
    static let shared = DisplayController()

    private var virtual: KDVirtualDisplay?
    /// The virtual display stands beside the others instead of replacing them.
    private var extends = false
    private var owner: ObjectIdentifier?
    /// Physical displays now mirroring the virtual one, with where they were.
    private var replaced: [(id: CGDirectDisplayID, origin: CGPoint)] = []
    /// Size in points of the computer's own main display before a virtual one took its place.
    private var ownSize = CGSize.zero
    private static let maxSide: UInt32 = 5120

    var canCreateDisplay: Bool { NSClassFromString("CGVirtualDisplay") != nil }

    func isExtension(_ id: CGDirectDisplayID) -> Bool { extends && id == virtual?.displayID }

    func displays() -> [DisplayInfo] {
        let names = Dictionary(NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, String)? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
            return (id, screen.localizedName)
        }, uniquingKeysWith: { a, _ in a })
        return active().map { id in
            let bounds = CGDisplayBounds(id), mode = CGDisplayCopyDisplayMode(id), isVirtual = id == virtual?.displayID
            // Some adapters report a blank name.
            let name = names[id]?.trimmingCharacters(in: .whitespaces) ?? ""
            return DisplayInfo(id: id, name: isVirtual ? "虚拟屏幕" : name.isEmpty ? "显示器" : name,
                               width: Int(bounds.width), height: Int(bounds.height),
                               pixelWidth: mode?.pixelWidth ?? Int(bounds.width), pixelHeight: mode?.pixelHeight ?? Int(bounds.height),
                               isMain: CGDisplayIsMain(id) != 0, isVirtual: isVirtual)
        }
    }

    /// Resolves what the viewer asked for to a display that exists now.
    func resolve(_ selection: DisplaySelection, for client: AnyObject) async throws -> CGDirectDisplayID {
        switch selection {
        case .main:
            await release(for: client)
            return CGMainDisplayID()
        case .physical(let id):
            // Looking at another display is no reason to remove the extra one.
            if !extends { await release(for: client) }
            return CGDisplayIsActive(id) != 0 ? id : CGMainDisplayID()
        case .fitted(let width, let height):
            return try await makeVirtual(width: width, height: height, extends: false, for: client)
        case .virtual(let width, let height, let extends):
            return try await makeVirtual(width: width, height: height, extends: extends, for: client)
        }
    }

    private func makeVirtual(width: Int, height: Int, extends: Bool, for client: AnyObject) async throws -> CGDirectDisplayID {
        noteOwnSize()
        let (w, h) = width > 0 && height > 0 ? Self.allowed(width, height) : Self.like(ownSize)
        owner = ObjectIdentifier(client)
        let display: KDVirtualDisplay
        if let virtual { display = virtual } else {
            guard canCreateDisplay else { throw HostError("这台电脑不支持创建虚拟显示器") }
            var made: KDVirtualDisplay?
            // Refused for a moment while the system is still removing an earlier one.
            for _ in 0..<20 {
                made = KDVirtualDisplay(name: "KadaRemote", width: w, height: h, maxWidth: Self.maxSide, maxHeight: Self.maxSide)
                if made != nil { break }
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard let made else { throw HostError("系统没有创建出虚拟显示器，请再试一次") }
            display = made
        }
        guard display.applyWidth(w, height: h, refreshRate: 60) else { throw HostError("虚拟显示器不接受 \(w)×\(h)") }
        virtual = display
        self.extends = extends
        let id = display.displayID
        for _ in 0..<60 {
            if let mode = CGDisplayCopyDisplayMode(id), CGDisplayIsActive(id) != 0 {
                if mode.width == Int(w), mode.height == Int(h), mode.pixelWidth == Int(w) * 2 { break }
                // A new display starts at 1x, which would make everything tiny.
                if let retina = Self.retinaMode(id, Int(w), Int(h)) {
                    guard retina.isUsableForDesktopGUI() else { break }
                    CGDisplaySetDisplayMode(id, retina, nil)
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard CGDisplayIsActive(id) != 0 else {
            forget()
            throw HostError("虚拟显示器没有上线")
        }
        if let mode = CGDisplayCopyDisplayMode(id), mode.width != Int(w) || mode.height != Int(h) || mode.pixelWidth != Int(w) * 2 {
            trace("虚拟显示器停在 \(mode.width)×\(mode.height)（像素 \(mode.pixelWidth)×\(mode.pixelHeight)），想要 \(w)×\(h)")
        }
        if extends {
            restore()
            placeBeside(id)
        } else if replaced.isEmpty {
            promote(id)
        }
        try? await Task.sleep(for: .milliseconds(200))
        return id
    }

    /// Mirroring changes the mode of the computer's own displays, so this only looks while none mirrors.
    private func noteOwnSize() {
        guard replaced.isEmpty else { return }
        let own = active().filter { $0 != virtual?.displayID }
        if let id = own.first(where: { CGDisplayIsMain($0) != 0 }) ?? own.first { ownSize = CGDisplayBounds(id).size }
    }

    /// A size with the shape of `size`, made smaller if a virtual display can't be that large.
    static func like(_ size: CGSize) -> (UInt32, UInt32) {
        guard size.width > 0, size.height > 0 else { return (1920, 1080) }
        let k = min(1, Double(maxSide / 2) / max(size.width, size.height))
        return allowed(Int((size.width * k).rounded()), Int((size.height * k).rounded()))
    }

    /// macOS offers no sharp mode below about 530 points on the short side, and wants
    /// even sizes. Too small a wish is enlarged in proportion.
    static func allowed(_ width: Int, _ height: Int) -> (UInt32, UInt32) {
        let w = Double(max(width, 1)), h = Double(max(height, 1)), limit = Double(maxSide / 2)
        let k = max(1, FittedLimits.shortSide / min(w, h))
        func side(_ v: Double) -> UInt32 { UInt32(min(max((v * k).rounded(), FittedLimits.shortSide), limit)) & ~1 }
        return (side(w), side(h))
    }

    private static func retinaMode(_ id: CGDirectDisplayID, _ width: Int, _ height: Int) -> CGDisplayMode? {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        return (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode])?.first {
            $0.width == width && $0.height == height && $0.pixelWidth == width * 2
        }
    }

    /// Makes `id` the main display and mirrors the others to it, so every window is on it.
    /// `.forAppOnly` undoes this by itself should the app quit or crash.
    private func promote(_ id: CGDirectDisplayID) {
        let others = active().filter { $0 != id }
        let before = others.map { ($0, CGDisplayBounds($0).origin) }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayOrigin(config, id, 0, 0)
        for other in others { CGConfigureDisplayMirrorOfDisplay(config, other, id) }
        if CGCompleteDisplayConfiguration(config, .forAppOnly) == .success {
            replaced = before
        }
    }

    /// Puts the virtual display to the right of all others, leaving the main one as it is.
    private func placeBeside(_ id: CGDirectDisplayID) {
        let others = active().filter { $0 != id }
        guard let right = others.map({ CGDisplayBounds($0).maxX }).max(), CGDisplayBounds(id).minX != right else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
        CGConfigureDisplayOrigin(config, id, Int32(right), 0)
        CGCompleteDisplayConfiguration(config, .forAppOnly)
    }

    /// Undoes `promote`.
    private func restore() {
        var config: CGDisplayConfigRef?
        if !replaced.isEmpty, CGBeginDisplayConfiguration(&config) == .success {
            for (id, _) in replaced { CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay) }
            for (id, origin) in replaced { CGConfigureDisplayOrigin(config, id, Int32(origin.x), Int32(origin.y)) }
            CGCompleteDisplayConfiguration(config, .forAppOnly)
        }
        replaced = []
    }

    private func forget() {
        virtual = nil
        extends = false
    }

    private func active() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        CGGetActiveDisplayList(16, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    /// Removes the virtual display if `client` was the last to ask for one.
    func release(for client: AnyObject) async {
        guard owner == ObjectIdentifier(client), virtual != nil else { return }
        owner = nil
        restore()
        forget()
        try? await Task.sleep(for: .milliseconds(300))
    }
}
#endif
