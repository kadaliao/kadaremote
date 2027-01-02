import Foundation

public enum Wire {
    public static let version = 1
    public static let defaultPort: UInt16 = 47820
    public static let bonjourType = "_kadaremote._tcp"
    /// Tailscale's MTU is 1280; minus IPv6 and UDP headers that leaves 1232.
    public static let maxDatagram = 1200
}

public enum DatagramType: UInt8, Sendable {
    // Viewer to host.
    case hello = 0x01, input = 0x02, feedback = 0x03, ping = 0x04, nack = 0x05
    // Host to viewer.
    case video = 0x11, audio = 0x12, cursor = 0x13, inputAck = 0x14, pong = 0x15, videoTail = 0x16
}

// MARK: - Control messages

public enum ControlMessage: Codable, Sendable {
    // Viewer to host.
    case requestHostInfo
    case requestThumbnail(maxWidth: Int)
    case requestApps
    case launchApp(bundleID: String)
    case startSession(SessionRequest)
    case updateSettings(StreamSettings)
    case selectDisplay(DisplaySelection)
    case stopSession
    case systemAction(SystemAction)
    case softKeyboard(active: Bool)
    case wake(macs: [String])

    // Both directions.
    case clipboard(ClipboardKind)
    case ping(Int)
    case pong(Int)

    // Host to viewer.
    case hostInfo(HostInfo)
    case thumbnail
    case apps([AppInfo])
    case sessionStarted(SessionStarted)
    case displays([DisplayInfo], current: UInt32)
    case cursorShape(CursorShape)
    case screenLocked(Bool)
    /// The last tap put the caret into a text field, or took it out.
    case textFocus(Bool)
    /// The current slide drags something instead of scrolling.
    case slideGrabbed
    /// Sent after connecting and whenever it changes.
    case route(Route)
    /// The computer's own displays are blacked out, or no longer are.
    case shielded(Bool)
    case sessionEnded(reason: String)
    case failed(String)

    // File channel.
    case listDirectory(path: String)
    case directory(DirectoryListing)
    case uploadBegin(FileOffer)
    case uploadReady(id: String, offset: Int64)
    case downloadBegin(id: String, path: String, offset: Int64)
    case downloadInfo(FileOffer)
    case fileChunk(id: String)
    case fileEnd(id: String)
    case fileDone(id: String, path: String)
    case fileFailed(id: String, message: String)
    /// Asks for a picture of what is in a file, `side` pixels at its longest.
    case requestPreview(path: String, side: Int)
    /// The attachment is a JPEG, or empty when there is nothing to show.
    case preview(path: String, side: Int)

    // Terminal channel. Positions count the bytes the shell has written since it began.
    case terminalOpen(TerminalRequest)
    case terminalOpened(TerminalOpened)
    /// Nothing opens before the computer's login password: ask again with one. Says what was wrong with the last.
    case terminalLocked(String?)
    /// The attachment is what was typed.
    case terminalInput
    /// The attachment is what the shell wrote.
    case terminalOutput
    /// Everything before this position has been shown.
    case terminalSeen(Int)
    case terminalResize(columns: Int, rows: Int)
    /// Leaving without this keeps the shell running.
    case terminalEnd
    case terminalClosed(TerminalClosed)

    // Port channel. The viewer opens tunnels and numbers them; both sides then move the bytes.
    /// What programs on the computer listen on. Sent after connecting and whenever it changes.
    case ports([ListeningPort])
    /// Not allowed at the moment, and why. `ports` follows once it is.
    case portsOff(String)
    case tunnelOpen(id: Int, port: Int)
    /// The attachment is what the program on this side wrote.
    case tunnelData(id: Int)
    /// So many bytes went on to the program on the other side: as many more may be sent.
    case tunnelTaken(id: Int, count: Int)
    /// This side has nothing more to say but still listens.
    case tunnelEnd(id: Int)
    /// Broken off, or never came about.
    case tunnelClosed(id: Int)
}

/// A port on the computer that some program listens on.
public struct ListeningPort: Codable, Sendable, Equatable, Identifiable {
    public var port: Int
    public var program: String
    /// Where the program was started, which tells two of the same name apart.
    public var folder: String?
    /// Likely something the user is working on, not a part of macOS or of an app.
    public var usual: Bool
    public var id: Int { port }

    public init(port: Int, program: String, folder: String? = nil, usual: Bool) {
        self.port = port; self.program = program; self.folder = folder; self.usual = usual
    }
}

public struct TerminalRequest: Codable, Sendable, Equatable {
    /// The shell shown before, to go on with it.
    public var id: String?
    /// How far its output has been shown.
    public var position: Int
    public var columns: Int
    public var rows: Int
    /// The computer's login password, as the user typed it.
    public var password: String?
    /// In its place when the connection broke: what `TerminalOpened` brought for this shell.
    public var pass: Data?

    public init(id: String? = nil, position: Int = 0, columns: Int, rows: Int, password: String? = nil, pass: Data? = nil) {
        self.id = id; self.position = position; self.columns = columns; self.rows = rows; self.password = password; self.pass = pass
    }
}

public struct TerminalOpened: Codable, Sendable, Equatable {
    public var id: String
    /// Where the output that follows begins. Anywhere but at the position asked for, the
    /// viewer starts over with an empty screen.
    public var position: Int
    /// Output before this is from earlier; questions in it have long been answered.
    public var end: Int
    /// Leads back to this shell without the password. Kept in memory only.
    public var pass: Data

    public init(id: String, position: Int, end: Int, pass: Data) { self.id = id; self.position = position; self.end = end; self.pass = pass }
}

public struct TerminalClosed: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case exited, refused }
    public var kind: Kind
    public var message: String

    public init(_ kind: Kind, _ message: String) { self.kind = kind; self.message = message }
}

/// How packets travel between the two devices.
public struct Route: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// Same network, without Tailscale.
        case local
        /// Tailscale got through the routers in between.
        case direct
        /// Tailscale found no direct way and passes everything through a server.
        case relay
    }
    public var kind: Kind
    /// Which server, for `relay`.
    public var via: String?

    public init(_ kind: Kind, via: String? = nil) { self.kind = kind; self.via = via }

    public var title: String {
        switch kind {
        case .local: "局域网"
        case .direct: "直连"
        case .relay: "中转"
        }
    }

    public var detail: String {
        switch kind {
        case .local: "局域网直连，没有经过 Tailscale"
        case .direct: "Tailscale 直连，没有经过中转"
        case .relay: "Tailscale 中转" + (via.map { "（\($0)）" } ?? "") + "，没有打通直连"
        }
    }
}

public enum ClipboardKind: String, Codable, Sendable { case text, png }

public enum SystemAction: String, Codable, Sendable, CaseIterable {
    case missionControl, showDesktop, appWindows, launchpad, spotlight, lockScreen, spaceLeft, spaceRight
    case volumeUp, volumeDown, mute, playPause, wakeDisplay
    /// Next input source, for example from English to Chinese.
    case switchInputSource
    /// Moves the frontmost window to the display that is being shown.
    case bringWindow
}

public struct HostInfo: Codable, Sendable, Equatable {
    public var name: String
    public var model: String
    public var os: String
    public var appVersion: String
    public var addresses: [String]
    public var macs: [String]
    public var displays: [DisplayInfo]
    public var canCapture: Bool
    public var canControl: Bool
    public var canCreateDisplay: Bool
    public var peers: [TailnetPeer]
    public var home: String
    /// Understands `InputEvent.tap` and `.slide`; missing from hosts before 0.2.
    public var touch: Bool?
    /// Understands `DisplaySelection.virtual`, `StreamSettings.shield` and the newest
    /// system actions; missing from hosts before 0.3.
    public var screens: Bool?
    /// Whether terminals are allowed; missing from hosts before 0.4.
    public var terminal: Bool?
    /// Whether ports may be mapped; missing from hosts before 0.5.
    public var ports: Bool?
    /// Answers `requestPreview`; missing from hosts before 0.6.
    public var previews: Bool?

    public init(name: String, model: String, os: String, appVersion: String, addresses: [String], macs: [String],
                displays: [DisplayInfo], canCapture: Bool, canControl: Bool, canCreateDisplay: Bool,
                peers: [TailnetPeer], home: String, touch: Bool? = nil, screens: Bool? = nil, terminal: Bool? = nil, ports: Bool? = nil,
                previews: Bool? = nil) {
        self.name = name; self.model = model; self.os = os; self.appVersion = appVersion
        self.addresses = addresses; self.macs = macs; self.displays = displays
        self.canCapture = canCapture; self.canControl = canControl
        self.canCreateDisplay = canCreateDisplay; self.peers = peers; self.home = home; self.touch = touch; self.screens = screens
        self.terminal = terminal; self.ports = ports; self.previews = previews
    }
}

public struct TailnetPeer: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var dnsName: String
    public var address: String
    public var os: String
    public var online: Bool

    public init(id: String, name: String, dnsName: String, address: String, os: String, online: Bool) {
        self.id = id; self.name = name; self.dnsName = dnsName
        self.address = address; self.os = os; self.online = online
    }
}

public enum FittedLimits {
    /// Smallest side of a fitted display, in points, that macOS still draws sharply.
    public static let shortSide = 540.0
}

public struct DisplayInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: UInt32
    public var name: String
    public var width: Int
    public var height: Int
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var isMain: Bool
    public var isVirtual: Bool

    public init(id: UInt32, name: String, width: Int, height: Int, pixelWidth: Int, pixelHeight: Int,
                isMain: Bool, isVirtual: Bool) {
        self.id = id; self.name = name; self.width = width; self.height = height
        self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
        self.isMain = isMain; self.isVirtual = isVirtual
    }
}

/// Which screen a session shows.
public enum DisplaySelection: Codable, Sendable, Equatable {
    /// The host's main display.
    case main
    case physical(UInt32)
    /// A virtual display of this size in points, rendered at 2x, instead of the others.
    case fitted(width: Int, height: Int)
    /// The same, but with `extends` it stands beside the others. 0×0 means as large as
    /// the computer's own main display.
    case virtual(width: Int, height: Int, extends: Bool)

    public var isVirtual: Bool {
        switch self {
        case .main, .physical: false
        case .fitted, .virtual: true
        }
    }
}

public struct StreamSettings: Codable, Sendable, Equatable {
    /// Longest side of the encoded picture in pixels; 0 keeps the display's own size.
    public var maxDimension: Int
    public var fps: Int
    /// Upper bound; the rate controller works below it.
    public var maxKbps: Int
    public var audio: Bool
    public var viewOnly: Bool
    /// Black out the computer's own displays.
    public var shield: Bool?
    /// Lock the computer before they show anything again.
    public var lockAfter: Bool?

    public init(maxDimension: Int, fps: Int, maxKbps: Int, audio: Bool, viewOnly: Bool = false, shield: Bool? = nil, lockAfter: Bool? = nil) {
        self.maxDimension = maxDimension; self.fps = fps; self.maxKbps = maxKbps
        self.audio = audio; self.viewOnly = viewOnly; self.shield = shield; self.lockAfter = lockAfter
    }
}

public struct SessionRequest: Codable, Sendable {
    public var display: DisplaySelection
    public var settings: StreamSettings

    public init(display: DisplaySelection, settings: StreamSettings) {
        self.display = display; self.settings = settings
    }
}

public struct SessionStarted: Codable, Sendable {
    public var connectionID: UInt32
    public var displays: [DisplayInfo]
    public var current: UInt32
    public var locked: Bool

    public init(connectionID: UInt32, displays: [DisplayInfo], current: UInt32, locked: Bool) {
        self.connectionID = connectionID; self.displays = displays; self.current = current; self.locked = locked
    }
}

/// The attachment is a PNG at 2x.
public struct CursorShape: Codable, Sendable, Equatable {
    public var width: Double
    public var height: Double
    public var hotX: Double
    public var hotY: Double

    public init(width: Double, height: Double, hotX: Double, hotY: Double) {
        self.width = width; self.height = height; self.hotX = hotX; self.hotY = hotY
    }
}

public struct AppInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var running: Bool
    public var icon: Data

    public init(id: String, name: String, running: Bool, icon: Data) {
        self.id = id; self.name = name; self.running = running; self.icon = icon
    }
}

public struct FileOffer: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var size: Int64

    public init(id: String, name: String, size: Int64) { self.id = id; self.name = name; self.size = size }
}

public struct DirectoryListing: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable, Identifiable {
        public var name: String
        public var isDirectory: Bool
        public var size: Int64
        public var modified: Date
        public var id: String { name }

        public init(name: String, isDirectory: Bool, size: Int64, modified: Date) {
            self.name = name; self.isDirectory = isDirectory; self.size = size; self.modified = modified
        }
    }

    public var path: String
    public var entries: [Entry]
    public var error: String?

    public init(path: String, entries: [Entry], error: String? = nil) {
        self.path = path; self.entries = entries; self.error = error
    }
}

/// Plaintext of one control frame: JSON length, JSON, attachment.
public enum ControlCodec {
    public static func encode(_ message: ControlMessage, attachment: Data = Data()) throws -> Data {
        let json = try JSONEncoder().encode(message)
        var w = ByteWriter(capacity: 4 + json.count + attachment.count)
        w.u32(UInt32(json.count))
        w.bytes(json)
        w.bytes(attachment)
        return w.data
    }

    /// Returns nil for messages this version does not know, so newer peers can add some.
    public static func decode(_ data: Data) throws -> (ControlMessage, Data)? {
        var r = ByteReader(data)
        let json = try r.bytes(Int(try r.u32()))
        guard let message = try? JSONDecoder().decode(ControlMessage.self, from: json) else { return nil }
        return (message, r.rest())
    }
}
