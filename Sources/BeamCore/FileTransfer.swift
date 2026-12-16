import AppKit

/// What one transfer is doing right now, for progress UI.
public struct TransferStatus {
    public enum State { case preparing, running, finishing, done, failed, cancelled }
    public let name: String
    public let incoming: Bool
    public let state: State
    public let bytes: UInt64
    public let total: UInt64
    /// Smoothed transfer speed.
    public let bytesPerSecond: Double
    /// Seconds since the transfer started (for "done in …").
    public let elapsed: Double
    /// Items still waiting after this one (sending side only).
    public let queued: Int
    public let isFolder: Bool

    public var fraction: Double { total > 0 ? min(1, Double(bytes) / Double(total)) : (state == .done ? 1 : 0) }
    public var isActive: Bool { state == .preparing || state == .running || state == .finishing }

    /// "Sending" / "Receiving" title line.
    public var title: String {
        switch state {
        case .preparing: return "Preparing \(name)…"
        case .running: return "\(incoming ? "Receiving" : "Sending") \(name)"
        case .finishing: return incoming ? "Saving \(name)…" : "Finishing \(name)…"
        case .done: return incoming ? "Received \(name)" : "Sent \(name)"
        case .failed: return "Couldn't \(incoming ? "receive" : "send") \(name)"
        case .cancelled: return "Cancelled \(name)"
        }
    }

    /// "1.2 GB of 4.1 GB · 38 MB/s · about 2 min left"
    public var detail: String {
        let size = { (b: UInt64) in ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .file) }
        var parts: [String] = []
        switch state {
        case .preparing:
            parts.append(isFolder ? "Packing folder" : "Starting")
        case .running:
            parts.append("\(size(bytes)) of \(size(total))")
            if bytesPerSecond > 1 {
                parts.append("\(size(UInt64(bytesPerSecond)))/s")
                let left = Double(total &- bytes) / bytesPerSecond
                parts.append(Self.timeLeft(left))
            }
        case .finishing:
            parts.append(incoming && isFolder ? "Unpacking folder" : size(total))
        case .done:
            parts.append(size(total))
            if elapsed >= 1 { parts.append("in \(Self.duration(elapsed))") }
            if incoming { parts.append("in Downloads") }
        case .failed: parts.append("The connection dropped or the file couldn't be read")
        case .cancelled: parts.append("\(size(bytes)) of \(size(total))")
        }
        if queued > 0 { parts.append("\(queued) more waiting") }
        return parts.joined(separator: " · ")
    }

    /// Short form for a menu-bar title: "↓ 34%".
    public var short: String {
        let arrow = incoming ? "↓" : "↑"
        switch state {
        case .preparing, .finishing: return "\(arrow) …"
        case .running: return String(format: "%@ %.0f%%", arrow, fraction * 100)
        default: return ""
        }
    }

    static func timeLeft(_ s: Double) -> String {
        guard s.isFinite else { return "" }
        if s < 5 { return "a few seconds left" }
        if s < 60 { return "\(Int((s / 5).rounded()) * 5) sec left" }
        if s < 3600 { return "about \(Int((s / 60).rounded())) min left" }
        return String(format: "about %d h %d min left", Int(s) / 3600, Int(s) % 3600 / 60)
    }

    static func duration(_ s: Double) -> String {
        if s < 60 { return String(format: "%.0f s", s) }
        if s < 3600 { return String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
        return String(format: "%d:%02d:%02d", Int(s) / 3600, Int(s) % 3600 / 60, Int(s) % 60)
    }
}

/// File (and folder) transfer over an existing Mac Duo connection.
///
/// Files go in 128 KB chunks with at most 2 chunks unacknowledged, so a big transfer never
/// parks more than ~256 KB in front of the video stream. Folders are zipped with `ditto` and
/// unpacked on arrival. Received items land in ~/Downloads and are revealed in Finder.
///
/// One instance per connection. All calls happen on `queue` (the connection's queue).
public final class FileTransfer {
    public var send: ((MsgType, Data) -> Void)?
    /// Progress for the UI, at most ~10 times a second per transfer plus every state change.
    public var onStatus: ((TransferStatus) -> Void)?
    public var onLog: ((String) -> Void)?

    private let queue: DispatchQueue
    /// Over the internet: smaller chunks, and only about 0.2 s worth of them in flight at the speed
    /// measured so far, so a slow link isn't blocked for the picture and a fast one is still used.
    public var far = false
    private var chunk: Int { far ? 32 * 1024 : 128 * 1024 }
    private func window(_ o: Outgoing) -> UInt64 {
        far ? UInt64(min(32, max(2, Int(o.meter.rate * 0.2) / chunk + 1))) : 2
    }
    private static let folderSuffix = ".macduo-folder.zip"

    public init(queue: DispatchQueue) { self.queue = queue }

    /// Speed + throttle bookkeeping for one transfer.
    private struct Meter {
        let start = Self.now()
        var lastT = Self.now()
        var lastB: UInt64 = 0
        var rate = 0.0
        var lastEmit: UInt64 = 0
        static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
        var elapsed: Double { Double(Self.now() &- start) / 1e9 }
        /// Feed the byte count; true when the UI should hear about it.
        mutating func update(_ b: UInt64) -> Bool {
            let t = Self.now()
            let dt = Double(t &- lastT) / 1e9
            if dt >= 0.25 {
                let inst = Double(b &- lastB) / dt
                rate = rate == 0 ? inst : rate * 0.7 + inst * 0.3
                lastT = t; lastB = b
            }
            guard t &- lastEmit >= 100_000_000 else { return false }
            lastEmit = t
            return true
        }
    }

    // MARK: Sending

    private struct Outgoing {
        let id: UInt32
        let name: String
        let url: URL
        let handle: FileHandle
        let size: UInt64
        var sent: UInt64 = 0
        var acked: UInt64 = 0
        let temp: URL?
        var meter = Meter()
    }
    private var pendingURLs: [URL] = []
    private var current: Outgoing?
    private var packingURL: URL?
    private var packing: String? { didSet { if packing == nil { packingURL = nil } } } // a folder is being zipped; it counts as the current send
    private var packGeneration = 0
    private var nextID: UInt32 = 1

    /// Something is being sent or received. Call on `queue`.
    public var busy: Bool { current != nil || packing != nil || !pendingURLs.isEmpty || !incoming.isEmpty }

    /// Queue files/folders for sending. Safe from any thread.
    public func sendFiles(_ urls: [URL]) {
        queue.async {
            self.pendingURLs += urls
            if let o = self.current { self.emitOut(o, .running) } // refresh "N more waiting"
            self.startNext()
        }
    }

    /// Stop everything in flight both ways and forget queued sends. Safe from any thread.
    public func cancelAll() {
        queue.async {
            let queued = self.pendingURLs.count
            self.pendingURLs.removeAll()
            if let name = self.packing {
                self.packing = nil
                self.packGeneration += 1
                self.emit(TransferStatus(name: name, incoming: false, state: .cancelled, bytes: 0, total: 0,
                                         bytesPerSecond: 0, elapsed: 0, queued: 0, isFolder: true))
            }
            if let o = self.current {
                var w = ByteWriter(); w.u32(o.id); w.u8(0)
                self.send?(.fileCancel, w.data)
                self.closeOutgoing(o)
                self.onLog?("files: cancelled sending \(self.displayName(o.name)) (\(queued) queued dropped)")
                self.emitOut(o, .cancelled)
            }
            for (id, inc) in self.incoming {
                var w = ByteWriter(); w.u32(id); w.u8(1)
                self.send?(.fileCancel, w.data)
                self.dropIncoming(id, inc, .cancelled)
            }
        }
    }

    private func startNext() {
        guard current == nil, packing == nil, !pendingURLs.isEmpty else { return }
        let url = pendingURLs.removeFirst()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { startNext(); return }

        if isDir.boolValue {
            // Zip off the network queue, then come back.
            let zip = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathComponent(url.lastPathComponent + Self.folderSuffix)
            packing = url.lastPathComponent
            packingURL = url
            let gen = packGeneration
            emit(TransferStatus(name: url.lastPathComponent, incoming: false, state: .preparing, bytes: 0, total: 0,
                                bytesPerSecond: 0, elapsed: 0, queued: pendingURLs.count, isFolder: true))
            DispatchQueue.global(qos: .userInitiated).async {
                try? FileManager.default.createDirectory(at: zip.deletingLastPathComponent(), withIntermediateDirectories: true)
                let ok = Self.ditto(["-c", "-k", "--sequesterRsrc", "--keepParent", url.path, zip.path])
                self.queue.async {
                    guard gen == self.packGeneration else { // cancelled while packing
                        try? FileManager.default.removeItem(at: zip.deletingLastPathComponent()); return
                    }
                    self.packing = nil
                    if ok { self.begin(url: zip, name: zip.lastPathComponent, temp: zip) }
                    else {
                        self.onLog?("files: could not pack folder \(url.lastPathComponent)")
                        self.emit(TransferStatus(name: url.lastPathComponent, incoming: false, state: .failed, bytes: 0, total: 0,
                                                 bytesPerSecond: 0, elapsed: 0, queued: self.pendingURLs.count, isFolder: true))
                        self.startNext()
                    }
                }
            }
            return
        }
        begin(url: url, name: url.lastPathComponent, temp: nil)
    }

    private func begin(url: URL, name: String, temp: URL?) {
        guard let h = try? FileHandle(forReadingFrom: url),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value else {
            onLog?("files: cannot read \(name)")
            emit(TransferStatus(name: displayName(name), incoming: false, state: .failed, bytes: 0, total: 0,
                                bytesPerSecond: 0, elapsed: 0, queued: pendingURLs.count, isFolder: false))
            startNext(); return
        }
        let id = nextID; nextID &+= 1
        let o = Outgoing(id: id, name: name, url: url, handle: h, size: size, temp: temp)
        current = o
        var w = ByteWriter()
        w.u32(id)
        let nb = Data(name.utf8)
        w.u16(UInt16(min(nb.count, 1000))); w.bytes(nb.prefix(1000))
        w.u64(size)
        send?(.fileOffer, w.data)
        onLog?("files: sending \(displayName(name)) (\(size) bytes)")
        emitOut(o, .running)
        pump()
    }

    private func pump() {
        guard var o = current else { return }
        while o.sent < o.size, (o.sent - o.acked) / UInt64(chunk) < window(o) {
            let data = (try? o.handle.read(upToCount: chunk)) ?? Data()
            if data.isEmpty { break }
            var w = ByteWriter()
            w.u32(o.id); w.u64(o.sent); w.bytes(data)
            send?(.fileChunk, w.data)
            o.sent += UInt64(data.count)
        }
        current = o
        if o.sent >= o.size, o.acked >= o.size { finishOutgoing() }
    }

    private func finishOutgoing() {
        guard let o = current else { return }
        var w = ByteWriter(); w.u32(o.id)
        send?(.fileDone, w.data)
        closeOutgoing(o)
        onLog?(String(format: "files: sent %@ in %.2f s", displayName(o.name), o.meter.elapsed))
        emitOut(o, .done)
        startNext()
    }

    private func closeOutgoing(_ o: Outgoing) {
        try? o.handle.close()
        if let t = o.temp { try? FileManager.default.removeItem(at: t.deletingLastPathComponent()) }
        current = nil
    }

    private func emitOut(_ o: Outgoing, _ state: TransferStatus.State) {
        emit(TransferStatus(name: displayName(o.name), incoming: false, state: state,
                            bytes: state == .done ? o.size : o.acked, total: o.size,
                            bytesPerSecond: o.meter.rate, elapsed: o.meter.elapsed,
                            queued: pendingURLs.count, isFolder: o.name.hasSuffix(Self.folderSuffix)))
    }

    // MARK: Receiving

    private struct Incoming {
        let name: String
        let size: UInt64
        let temp: URL
        let handle: FileHandle
        var received: UInt64 = 0
        var meter = Meter()
    }
    private var incoming: [UInt32: Incoming] = [:]

    /// Feed any file message received on the connection.
    public func handle(_ type: MsgType, _ data: Data) {
        var r = ByteReader(data)
        switch type {
        case .fileOffer:
            guard let id = try? r.u32(), let nl = try? r.u16(), let nb = try? r.take(Int(nl)),
                  let size = try? r.u64() else { return }
            // Never trust a path from the other side: keep only the last component.
            var name = (String(data: nb, encoding: .utf8) ?? "file")
            name = (name as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "-")
            if name.isEmpty || name == "." || name == ".." { name = "file" }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MacDuo-incoming", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let temp = dir.appendingPathComponent(UUID().uuidString)
            FileManager.default.createFile(atPath: temp.path, contents: nil)
            guard let h = try? FileHandle(forWritingTo: temp) else { return }
            let inc = Incoming(name: name, size: size, temp: temp, handle: h)
            incoming[id] = inc
            onLog?("files: receiving \(displayName(name)) (\(size) bytes)")
            emitIn(inc, .running)
            if size == 0 { ack(id, 0) }

        case .fileChunk:
            guard let id = try? r.u32(), let offset = try? r.u64(), var inc = incoming[id] else { return }
            let bytes = r.rest()
            guard offset == inc.received else { return } // TCP keeps order; anything else is garbage
            inc.handle.write(bytes)
            inc.received += UInt64(bytes.count)
            let show = inc.meter.update(inc.received)
            incoming[id] = inc
            ack(id, inc.received)
            if show { emitIn(inc, .running) }

        case .fileAck:
            guard let id = try? r.u32(), let got = try? r.u64(), var o = current, o.id == id else { return }
            o.acked = max(o.acked, got)
            let show = o.meter.update(o.acked)
            current = o
            if show, o.acked < o.size { emitOut(o, .running) }
            pump()

        case .fileDone:
            guard let id = try? r.u32(), let inc = incoming.removeValue(forKey: id) else { return }
            try? inc.handle.close()
            guard inc.received == inc.size else {
                onLog?("files: \(inc.name) incomplete (\(inc.received)/\(inc.size)), discarded")
                try? FileManager.default.removeItem(at: inc.temp)
                emitIn(inc, .failed)
                return
            }
            deliver(inc)

        case .fileCancel:
            guard let id = try? r.u32(), let side = try? r.u8() else { return }
            if side == 0, let inc = incoming[id] {
                onLog?("files: sender cancelled \(displayName(inc.name))")
                dropIncoming(id, inc, .cancelled)
            } else if side == 1, let o = current, o.id == id {
                onLog?("files: receiver cancelled \(displayName(o.name))")
                closeOutgoing(o)
                emitOut(o, .cancelled)
                startNext()
            }

        default: break
        }
    }

    /// What this connection hasn't begun to send, for the one that takes over. Call on `queue`.
    public func takeUnsent() -> [URL] {
        let urls = (packingURL.map { [$0] } ?? []) + pendingURLs
        pendingURLs.removeAll()
        if packing != nil { packing = nil; packGeneration += 1 }
        return urls
    }

    /// The connection went away: drop partial files, forget queued sends.
    public func reset() {
        for (id, inc) in incoming { dropIncoming(id, inc, .failed) }
        if let o = current { closeOutgoing(o); emitOut(o, .failed) }
        let lost = pendingURLs.count
        pendingURLs.removeAll()
        if let name = packing {
            packing = nil
            packGeneration += 1
            onLog?("files: connection lost while packing \(name) (\(lost) more waiting)")
            emit(TransferStatus(name: name, incoming: false, state: .failed, bytes: 0, total: 0,
                                bytesPerSecond: 0, elapsed: 0, queued: 0, isFolder: true))
        }
    }

    private func dropIncoming(_ id: UInt32, _ inc: Incoming, _ state: TransferStatus.State) {
        try? inc.handle.close()
        try? FileManager.default.removeItem(at: inc.temp)
        incoming[id] = nil
        emitIn(inc, state)
    }

    private func emitIn(_ inc: Incoming, _ state: TransferStatus.State, name: String? = nil) {
        emit(TransferStatus(name: name ?? displayName(inc.name), incoming: true, state: state,
                            bytes: state == .done || state == .finishing ? inc.size : inc.received, total: inc.size,
                            bytesPerSecond: inc.meter.rate, elapsed: inc.meter.elapsed, queued: 0,
                            isFolder: inc.name.hasSuffix(Self.folderSuffix)))
    }

    private func emit(_ s: TransferStatus) { onStatus?(s) }

    private func ack(_ id: UInt32, _ got: UInt64) {
        var w = ByteWriter(); w.u32(id); w.u64(got)
        send?(.fileAck, w.data)
    }

    private func deliver(_ inc: Incoming) {
        emitIn(inc, .finishing)
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        let isFolder = inc.name.hasSuffix(Self.folderSuffix)
        DispatchQueue.global(qos: .userInitiated).async {
            var final: URL
            if isFolder {
                // Unpack into a scratch dir, then move the folder into Downloads.
                let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                _ = Self.ditto(["-x", "-k", inc.temp.path, scratch.path])
                try? FileManager.default.removeItem(at: inc.temp)
                guard let top = (try? FileManager.default.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil))?
                        .first(where: { !$0.lastPathComponent.hasPrefix("__MACOSX") }) else {
                    self.queue.async { self.emitIn(inc, .failed) }
                    return
                }
                final = Self.unique(downloads.appendingPathComponent(top.lastPathComponent))
                try? FileManager.default.moveItem(at: top, to: final)
                try? FileManager.default.removeItem(at: scratch)
            } else {
                final = Self.unique(downloads.appendingPathComponent(inc.name))
                try? FileManager.default.moveItem(at: inc.temp, to: final)
            }
            self.queue.async {
                self.onLog?(String(format: "files: received %@ → %@ in %.2f s", final.lastPathComponent, final.path, inc.meter.elapsed))
                self.emitIn(inc, .done, name: final.lastPathComponent)
            }
            DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([final]) }
        }
    }

    // MARK: Helpers

    private func displayName(_ n: String) -> String {
        n.hasSuffix(Self.folderSuffix) ? String(n.dropLast(Self.folderSuffix.count)) : n
    }

    private static func unique(_ url: URL) -> URL {
        var u = url
        var i = 2
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        while FileManager.default.fileExists(atPath: u.path) {
            u = url.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)")
            i += 1
        }
        return u
    }

    @discardableResult
    private static func ditto(_ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = args
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
    }
}
