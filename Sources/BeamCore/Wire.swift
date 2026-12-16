import Foundation
import Network
import CryptoKit
import Security

// MARK: - Constants

public enum Beam {
    public static let serviceType = "_beam._tcp"
    public static let defaultPort: UInt16 = 7420

    /// Upper-case, strip dashes/spaces so "abcd-efgh" == "ABCDEFGH".
    public static func normalize(code: String) -> String {
        code.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    /// 12 chars from a 31-symbol alphabet (~59 bits), shown as XXXX-XXXX-XXXX.
    public static func newCode() -> String {
        let alphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")
        var rng = SystemRandomNumberGenerator()
        let raw = (0..<12).map { _ in alphabet[Int(rng.next(upperBound: UInt32(alphabet.count)))] }
        return stride(from: 0, to: 12, by: 4).map { String(raw[$0..<$0 + 4]) }.joined(separator: "-")
    }

    /// TCP + TLS with a pre-shared key derived from the pairing code.
    /// Wrong code → TLS handshake fails, so nothing unauthenticated ever reaches the app.
    /// How the viewer reaches the host.
    ///  - lan:    router / Ethernet / Thunderbolt bridge, IPv4.
    ///  - direct: Apple's peer-to-peer Wi-Fi (AWDL — the link AirPlay and AirDrop use).
    ///            No shared router needed, just Wi-Fi on and the Macs near each other.
    ///  - tailscale: the person's own Tailscale network, from anywhere with internet.
    ///  - any:    host side: accept them all.
    public enum Link: String { case lan, direct, tailscale, any

        /// Internet speeds and delays instead of those of one room.
        public var far: Bool { self == .tailscale }
        /// Biggest clipboard worth sending: it holds up the picture and the keys until it is through.
        public var maxClipboardBytes: Int { far ? 1 << 20 : .max }
    }

    public static func parameters(code: String, link: Link = .any, interface: NWInterface? = nil) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2

        let tls = NWProtocolTLS.Options()
        let key = SymmetricKey(data: Data(normalize(code: code).utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data("beam-psk-v1".utf8), using: key)
        let psk = Data(mac).withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("beam".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions,
                                                psk as __DispatchData,
                                                identity as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions,
                                                    tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)

        let params = NWParameters(tls: tls, tcp: tcp)
        switch link {
        case .lan:
            // The Mac mini's IPv6 is broken, so stick to IPv4 on the LAN.
            params.includePeerToPeer = false
            params.prohibitedInterfaceTypes = [.other]
            if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
        case .direct:
            // AWDL is IPv6 link-local only and macOS reports it as a Wi-Fi interface,
            // so pin the connection to the awdl interface Bonjour found the host on.
            params.includePeerToPeer = true
            if let interface { params.requiredInterface = interface }
        case .tailscale:
            // Only through a VPN interface (macOS calls those "other"). With Tailscale off, its
            // 100.x addresses would otherwise go out to the internet provider's network.
            // (Requiring .other does nothing: it is also the value for "no requirement".)
            params.includePeerToPeer = false
            params.prohibitedInterfaceTypes = [.wifi, .wiredEthernet, .cellular, .loopback]
        case .any:
            params.includePeerToPeer = true
        }
        params.serviceClass = .interactiveVideo
        return params
    }
}

// MARK: - Messages

public enum MsgType: UInt8 {
    case format = 1          // host → view: codec + parameter sets (sent before every keyframe)
    case frame = 2           // host → view: u8 isKey + u32 seq + u64 captureNs (host clock) + AVCC frame bytes
    case input = 10          // view → host: InputEvent
    case keyframeRequest = 11 // view → host
    case ping = 12            // view → host: opaque payload, echoed back as .pong
    case pong = 13            // host → view
    case frameAck = 14        // view → host: u32 seq of the newest frame received
    case clipboard = 15       // both ways: ClipboardSync payload
    case fileOffer = 16       // both ways: u32 id, u16+name, u64 size
    case fileChunk = 17       // u32 id, u64 offset, bytes
    case fileAck = 18         // u32 id, u64 bytes received so far
    case fileDone = 19        // u32 id
    case fileCancel = 20      // u32 id, u8 side (0 = sender's own transfer, 1 = the receiver gave up on it)
    case displayRequest = 21  // view → host: DisplayRequest (which screen to stream, at what size)
    case hostNotice = 22      // host → view: UTF-8 text to show while there is no picture (line 1 = title)
    case hostAddress = 23     // host → view: HostAddress (how to reach it from far away)
}

/// Sent by the viewer right after connecting. `extend` asks the host for a virtual display of
/// the viewer's own size (like Sidecar); otherwise the host mirrors its main display.
public struct DisplayRequest {
    public var extend: Bool
    /// With `extend`: make that display the host's main one (menu bar, Dock, open windows).
    public var main: Bool
    /// The person just picked `main`: take it even if another viewer has it.
    public var takeMain: Bool
    public var pixelWidth: Int, pixelHeight: Int   // what the viewer's screen shows, in pixels
    public var pointWidth: Int, pointHeight: Int   // same in points (pixels / backing scale)
    public var mmWidth: Int, mmHeight: Int         // physical size, for a sensible DPI
    public var fps: Int
    public var viewerID: String                    // stable per viewer Mac, to keep its display across reconnects
    public var viewerName: String

    public init(extend: Bool, main: Bool = false, takeMain: Bool = false, pixelWidth: Int, pixelHeight: Int, pointWidth: Int, pointHeight: Int,
                mmWidth: Int, mmHeight: Int, fps: Int, viewerID: String, viewerName: String) {
        self.extend = extend; self.main = extend && main; self.takeMain = self.main && takeMain
        self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
        self.pointWidth = pointWidth; self.pointHeight = pointHeight
        self.mmWidth = mmWidth; self.mmHeight = mmHeight
        self.fps = fps; self.viewerID = viewerID; self.viewerName = viewerName
    }

    public var hiDPI: Bool { pixelWidth >= pointWidth * 3 / 2 }

    public var data: Data {
        var w = ByteWriter()
        w.u8(!extend ? 0 : !main ? 1 : !takeMain ? 2 : 3)
        for v in [pixelWidth, pixelHeight, pointWidth, pointHeight, mmWidth, mmHeight] { w.u16(UInt16(clamping: v)) }
        w.u8(UInt8(clamping: fps))
        for s in [viewerID, viewerName] { let b = Data(s.utf8.prefix(200)); w.u16(UInt16(b.count)); w.bytes(b) }
        return w.data
    }

    public init?(_ data: Data) {
        var r = ByteReader(data)
        guard let e = try? r.u8(), let pw = try? r.u16(), let ph = try? r.u16(), let qw = try? r.u16(), let qh = try? r.u16(),
              let mw = try? r.u16(), let mh = try? r.u16(), let f = try? r.u8(),
              let il = try? r.u16(), let id = try? r.take(Int(il)), let nl = try? r.u16(), let nm = try? r.take(Int(nl)) else { return nil }
        self.init(extend: e >= 1, main: e >= 2, takeMain: e == 3, pixelWidth: Int(pw), pixelHeight: Int(ph), pointWidth: Int(qw), pointHeight: Int(qh),
                  mmWidth: Int(mw), mmHeight: Int(mh), fps: Int(f),
                  viewerID: String(decoding: id, as: UTF8.self), viewerName: String(decoding: nm, as: UTF8.self))
    }
}

public enum Codec: UInt8 { case h264 = 0, hevc = 1 }

/// Bytes before the AVCC data in a .frame payload.
public let frameHeaderSize = 13

public enum InputKind: UInt8 {
    case move = 1, down = 2, up = 3, scroll = 4, key = 5
}

// MARK: - Byte helpers (big endian)

public struct ByteWriter {
    public private(set) var data = Data()
    public init() {}
    public mutating func u8(_ v: UInt8) { data.append(v) }
    public mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    public mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    public mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    public mutating func f32(_ v: Float) { u32(v.bitPattern) }
    public mutating func bytes(_ d: Data) { data.append(d) }
}

public struct ByteReader {
    public struct EOF: Error {}
    private let data: Data
    private var pos = 0
    public init(_ d: Data) { data = Data(d) } // rebase indices to 0
    public mutating func take(_ n: Int) throws -> Data {
        guard n >= 0, pos + n <= data.count else { throw EOF() }
        defer { pos += n }
        return data.subdata(in: pos..<pos + n)
    }
    private mutating func int<T: FixedWidthInteger>(_: T.Type) throws -> T {
        let d = try take(MemoryLayout<T>.size)
        return d.reduce(T(0)) { ($0 << 8) | T($1) }
    }
    public mutating func u8() throws -> UInt8 { try int(UInt8.self) }
    public mutating func u16() throws -> UInt16 { try int(UInt16.self) }
    public mutating func u32() throws -> UInt32 { try int(UInt32.self) }
    public mutating func u64() throws -> UInt64 { try int(UInt64.self) }
    public mutating func f32() throws -> Float { Float(bitPattern: try u32()) }
    public mutating func rest() -> Data { defer { pos = data.count }; return data.subdata(in: pos..<data.count) }
}

// MARK: - Framed connection: [type u8][len u32][payload]

public final class FramedConnection {
    public let connection: NWConnection
    public let queue: DispatchQueue
    public var onMessage: ((MsgType, Data) -> Void)?
    public var onState: ((NWConnection.State) -> Void)?
    private static let maxLen = 64 << 20

    public init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    public func start() {
        // Strong capture on purpose: the connection keeps this wrapper alive until it is
        // cancelled, so callers don't need to hold accepted connections themselves.
        connection.stateUpdateHandler = { st in
            self.onState?(st)
            switch st {
            case .ready: self.readHeader()
            case .failed: self.connection.cancel()
            case .cancelled:
                self.connection.stateUpdateHandler = nil
                self.onMessage = nil
                self.onState = nil
            default: break
            }
        }
        connection.start(queue: queue)
    }

    public func cancel() { connection.cancel() }

    public func send(_ type: MsgType, _ payload: Data, completion: (() -> Void)? = nil) {
        var w = ByteWriter()
        w.u8(type.rawValue)
        w.u32(UInt32(payload.count))
        w.bytes(payload)
        connection.send(content: w.data, completion: .contentProcessed { _ in completion?() })
    }

    private func readHeader() {
        connection.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] data, _, done, err in
            guard let self else { return }
            guard err == nil, let data, data.count == 5 else { if done || err != nil { self.connection.cancel() }; return }
            var r = ByteReader(data)
            let rawType = (try? r.u8()) ?? 0
            let len = Int((try? r.u32()) ?? 0)
            guard len <= Self.maxLen else { self.connection.cancel(); return }
            let type = MsgType(rawValue: rawType)
            if len == 0 {
                if let type { self.onMessage?(type, Data()) }
                self.readHeader()
                return
            }
            self.connection.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] body, _, done, err in
                guard let self else { return }
                guard err == nil, let body, body.count == len else { self.connection.cancel(); return }
                if let type { self.onMessage?(type, body) } // unknown types are skipped
                self.readHeader()
            }
        }
    }
}
