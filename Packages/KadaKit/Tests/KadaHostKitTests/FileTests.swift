#if os(macOS)
import CoreGraphics
import Foundation
import ImageIO
import KadaClientKit
import KadaCore
import Testing
import UniformTypeIdentifiers
@testable import KadaHostKit

@Suite(.serialized) @MainActor struct Files {
    /// A connected viewer, with folders for both sides.
    @MainActor private final class Desk {
        let pair: Pair
        let session: RemoteSession
        let files: FileTransfers
        let there = URL.temporaryDirectory.appending(path: "kada-there-" + UUID().uuidString).resolvingSymlinksInPath()
        let here = URL.temporaryDirectory.appending(path: "kada-here-" + UUID().uuidString)

        init() async throws {
            pair = try await Pair()
            session = RemoteSession(device: pair.device, store: pair.store, identity: pair.identity, me: pair.me)
            files = FileTransfers(session: session, store: pair.store, identity: pair.identity, me: pair.me, destination: here)
            for folder in [there, here] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            session.open()
            let session = session
            try await Files.until("the computer's details") { session.info != nil }
        }

        func close() {
            files.close()
            session.close()
            pair.close()
            for folder in [there, here] { try? FileManager.default.removeItem(at: folder) }
        }

        func entry(_ name: String) async throws -> (DirectoryListing.Entry, String) {
            files.list(there.path)
            let files = files
            try await Files.until("listing of \(name)") { files.listing?.entries.contains { $0.name == name } == true }
            return (files.listing!.entries.first { $0.name == name }!, there.appending(path: name).path)
        }
    }

    fileprivate static func until(_ what: String, seconds: Double = 15, _ done: () -> Bool) async throws {
        let limit = Date.now + seconds
        while !done() {
            guard Date.now < limit else { Issue.record("waited for \(what)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func picture(_ width: Int, _ height: Int, to url: URL, clear: Bool = false) throws {
        let c = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        if !clear { c.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: width, height: height)) }
        let to = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(to, c.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(to))
    }

    private func decode(_ data: Data?) throws -> CGImage {
        let data = try #require(data)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func middle(_ image: CGImage) -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let c = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        c.draw(image, in: CGRect(x: -image.width / 2, y: -image.height / 2, width: image.width, height: image.height))
        return Array(pixel[0..<3])
    }

    @Test func showsWhatIsInAFile() async throws {
        let desk = try await Desk()
        defer { desk.close() }
        #expect(desk.files.canPreview == true)
        try picture(3000, 1500, to: desk.there.appending(path: "red.png"))
        try picture(400, 400, to: desk.there.appending(path: "clear.png"), clear: true)
        try Data("第一行\nsecond line\n".utf8).write(to: desk.there.appending(path: "notes.txt"))
        try Data((0..<5000).map { _ in UInt8.random(in: 0...255) }).write(to: desk.there.appending(path: "noise.bin"))

        let (red, path) = try await desk.entry("red.png")
        // Rows and the page of a file ask at the same time.
        async let small = desk.files.preview(of: red, at: path, side: 120)
        async let again = desk.files.preview(of: red, at: path, side: 120)
        async let large = desk.files.preview(of: red, at: path, side: 1200)
        let (a, b, c) = (try decode(await small), await again, try decode(await large))
        #expect((a.width, a.height) == (120, 60) && (c.width, c.height) == (1200, 600), "\(a.width)×\(a.height), \(c.width)×\(c.height)")
        #expect(b != nil)
        let color = middle(c)
        #expect(color[0] > 230 && color[1] < 40 && color[2] < 40, "\(color)")

        let (clear, clearPath) = try await desk.entry("clear.png")
        let white = middle(try decode(await desk.files.preview(of: clear, at: clearPath, side: 120)))
        #expect(white.allSatisfy { $0 > 240 }, "\(white)")
        let (notes, notesPath) = try await desk.entry("notes.txt")
        #expect(await desk.files.preview(of: notes, at: notesPath, side: 300) != nil)
        let (noise, noisePath) = try await desk.entry("noise.bin")
        #expect(await desk.files.preview(of: noise, at: noisePath, side: 120) == nil)
        #expect(await desk.files.preview(of: noise, at: "/nowhere/at-all", side: 120) == nil)
    }

    @Test func nobodyWaitsForALostConnection() async throws {
        let desk = try await Desk()
        defer { desk.close() }
        try picture(3000, 1500, to: desk.there.appending(path: "red.png"))
        let (red, path) = try await desk.entry("red.png")
        let asked = Task { await desk.files.preview(of: red, at: path, side: 1999) }
        await Task.yield()
        desk.files.close()
        // Returning at all is what counts.
        _ = await asked.value
    }

    @Test func downloadsTellHowFarTheyAre() async throws {
        let desk = try await Desk()
        defer { desk.close() }
        let data = Data((0..<1 << 20).map { _ in UInt8.random(in: 0...255) })
        let big = desk.there.appending(path: "big.bin")
        #expect(FileManager.default.createFile(atPath: big.path, contents: nil))
        let writer = try FileHandle(forWritingTo: big)
        for _ in 0..<1500 { try writer.write(contentsOf: data) }
        try writer.close()
        let size = Int64(1500 << 20), files = desk.files

        #expect(files.download(of: big.path, size: size) == nil && files.overall == nil)
        files.download(big.path, size: size)
        // Tapping twice makes no second copy.
        files.download(big.path, size: size)
        #expect(files.transfers.count == 1 && files.overall?.count == 1)
        var seen: [Int64] = [], fastest = 0.0
        try await Self.until("the download", seconds: 60) {
            if let t = files.download(of: big.path, size: size), t.state == .running, seen.last != t.moved { seen.append(t.moved); fastest = max(fastest, t.rate) }
            return files.transfers.first?.isActive == false
        }
        let done = try #require(files.download(of: big.path, size: size))
        #expect(done.state == .done && done.moved == size && done.rate == 0 && files.overall == nil)
        #expect(seen.count >= 3 && seen == seen.sorted() && fastest > 1_000_000, "\(seen.count) steps, \(fastest)")
        let local = try #require(done.local)
        #expect(try FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int64 == size)
        // A copy of something else than what is there now doesn't count, nor does one that was thrown away.
        #expect(files.download(of: big.path, size: size + 1) == nil)
        try FileManager.default.removeItem(at: local)
        #expect(files.download(of: big.path, size: size) == nil)
    }

    @Test func togetherTheyNeverFallBack() async throws {
        let desk = try await Desk()
        defer { desk.close() }
        let files = desk.files, sizes = [2 << 20, 60 << 20, 400 << 20]
        for (i, size) in sizes.enumerated() {
            try Data(count: size).write(to: desk.there.appending(path: "\(i).bin"))
            files.download(desk.there.appending(path: "\(i).bin").path, size: Int64(size))
        }
        var seen: [Double] = [], counts: Set<Int> = []
        try await Self.until("all of them", seconds: 30) {
            if let all = files.overall { seen.append(all.fraction); counts.insert(all.count) }
            return files.overall == nil
        }
        #expect(files.transfers.allSatisfy { $0.state == .done } && files.transfers.count == 3)
        #expect(seen == seen.sorted() && counts.contains(3) && counts.contains(1), "\(counts) \(seen)")
        // What comes later starts from nothing again.
        files.download(desk.there.appending(path: "2.bin").path + "/../1.bin", size: Int64(sizes[1]))
        #expect(files.overall?.fraction == 0 && files.overall?.count == 1)
    }

    @Test func cancelledAndFailedDownloads() async throws {
        let desk = try await Desk()
        defer { desk.close() }
        let files = desk.files
        files.download("/nowhere/at-all", size: 10)
        try await Self.until("failure") { files.transfers.first?.isActive == false }
        guard case .failed = files.transfers.first?.state else { Issue.record("\(files.transfers)"); return }
        #expect(files.overall == nil)

        let data = Data(count: 300 << 20), big = desk.there.appending(path: "big.bin")
        try data.write(to: big)
        files.download(big.path, size: Int64(data.count))
        let id = try #require(files.transfers.first?.id)
        // Before the computer has answered: nothing may be left behind.
        files.cancel(id)
        try await Task.sleep(for: .milliseconds(400))
        #expect(!FileManager.default.fileExists(atPath: URL.temporaryDirectory.appending(path: "\(id).kadapart").path))
        #expect(files.download(of: big.path, size: Int64(data.count)) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: desk.here.path).isEmpty)
    }
}
#endif
