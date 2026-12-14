import AppKit

/// File (and folder) transfer over an existing Mac Duo connection.
///
/// Files go in 128 KB chunks with at most 2 chunks unacknowledged, so a big transfer never
/// parks more than ~256 KB in front of the video stream. Folders are zipped with `ditto` and
/// unpacked on arrival. Received items land in ~/Downloads and are revealed in Finder.
///
/// One instance per connection. All calls happen on `queue` (the connection's queue).
public final class FileTransfer {
    public var send: ((MsgType, Data) -> Void)?
    /// (file name, fraction 0…1, finished, incoming)
    public var onProgress: ((String, Double, Bool, Bool) -> Void)?
    public var onLog: ((String) -> Void)?

    private let queue: DispatchQueue
    private static let chunk = 128 * 1024
    private static let window: UInt64 = 2
    private static let folderSuffix = ".macduo-folder.zip"

    public init(queue: DispatchQueue) { self.queue = queue }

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
    }
    private var pendingURLs: [URL] = []
    private var current: Outgoing?
    private var packing = false // a folder is being zipped; it counts as the current send
    private var nextID: UInt32 = 1

    /// Queue files/folders for sending. Safe from any thread.
    public func sendFiles(_ urls: [URL]) {
        queue.async {
            self.pendingURLs += urls
            self.startNext()
        }
    }

    private func startNext() {
        guard current == nil, !packing, !pendingURLs.isEmpty else { return }
        let url = pendingURLs.removeFirst()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { startNext(); return }

        if isDir.boolValue {
            // Zip off the network queue, then come back.
            let zip = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathComponent(url.lastPathComponent + Self.folderSuffix)
            packing = true
            DispatchQueue.global(qos: .userInitiated).async {
                try? FileManager.default.createDirectory(at: zip.deletingLastPathComponent(), withIntermediateDirectories: true)
                let ok = Self.ditto(["-c", "-k", "--sequesterRsrc", "--keepParent", url.path, zip.path])
                self.queue.async {
                    self.packing = false
                    if ok { self.begin(url: zip, name: zip.lastPathComponent, temp: zip) }
                    else { self.onLog?("files: could not pack folder \(url.lastPathComponent)"); self.startNext() }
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
            startNext(); return
        }
        let id = nextID; nextID &+= 1
        current = Outgoing(id: id, name: name, url: url, handle: h, size: size, temp: temp)
        var w = ByteWriter()
        w.u32(id)
        let nb = Data(name.utf8)
        w.u16(UInt16(min(nb.count, 1000))); w.bytes(nb.prefix(1000))
        w.u64(size)
        send?(.fileOffer, w.data)
        onLog?("files: sending \(displayName(name)) (\(size) bytes)")
        onProgress?(displayName(name), 0, false, false)
        pump()
    }

    private func pump() {
        guard var o = current else { return }
        while o.sent < o.size, (o.sent - o.acked) / UInt64(Self.chunk) < Self.window {
            let data = (try? o.handle.read(upToCount: Self.chunk)) ?? Data()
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
        try? o.handle.close()
        if let t = o.temp { try? FileManager.default.removeItem(at: t.deletingLastPathComponent()) }
        onLog?("files: sent \(displayName(o.name))")
        onProgress?(displayName(o.name), 1, true, false)
        current = nil
        startNext()
    }

    // MARK: Receiving

    private struct Incoming {
        let name: String
        let size: UInt64
        let temp: URL
        let handle: FileHandle
        var received: UInt64 = 0
        var lastReport = 0.0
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
            incoming[id] = Incoming(name: name, size: size, temp: temp, handle: h)
            onLog?("files: receiving \(displayName(name)) (\(size) bytes)")
            onProgress?(displayName(name), 0, false, true)
            if size == 0 { ack(id, 0) }

        case .fileChunk:
            guard let id = try? r.u32(), let offset = try? r.u64(), var inc = incoming[id] else { return }
            let bytes = r.rest()
            guard offset == inc.received else { return } // TCP keeps order; anything else is garbage
            inc.handle.write(bytes)
            inc.received += UInt64(bytes.count)
            let frac = inc.size > 0 ? Double(inc.received) / Double(inc.size) : 1
            if frac - inc.lastReport >= 0.02 { inc.lastReport = frac; onProgress?(displayName(inc.name), frac, false, true) }
            incoming[id] = inc
            ack(id, inc.received)

        case .fileAck:
            guard let id = try? r.u32(), let got = try? r.u64(), var o = current, o.id == id else { return }
            o.acked = max(o.acked, got)
            current = o
            if o.acked > 0 { onProgress?(displayName(o.name), Double(o.acked) / Double(max(o.size, 1)), false, false) }
            pump()

        case .fileDone:
            guard let id = try? r.u32(), let inc = incoming.removeValue(forKey: id) else { return }
            try? inc.handle.close()
            guard inc.received == inc.size else {
                onLog?("files: \(inc.name) incomplete (\(inc.received)/\(inc.size)), discarded")
                try? FileManager.default.removeItem(at: inc.temp)
                return
            }
            deliver(inc)

        default: break
        }
    }

    /// The connection went away: drop partial files, forget queued sends.
    public func reset() {
        for (_, inc) in incoming { try? inc.handle.close(); try? FileManager.default.removeItem(at: inc.temp) }
        incoming.removeAll()
        if let o = current { try? o.handle.close(); if let t = o.temp { try? FileManager.default.removeItem(at: t.deletingLastPathComponent()) } }
        current = nil
        pendingURLs.removeAll()
    }

    private func ack(_ id: UInt32, _ got: UInt64) {
        var w = ByteWriter(); w.u32(id); w.u64(got)
        send?(.fileAck, w.data)
    }

    private func deliver(_ inc: Incoming) {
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
                        .first(where: { !$0.lastPathComponent.hasPrefix("__MACOSX") }) else { return }
                final = Self.unique(downloads.appendingPathComponent(top.lastPathComponent))
                try? FileManager.default.moveItem(at: top, to: final)
                try? FileManager.default.removeItem(at: scratch)
            } else {
                final = Self.unique(downloads.appendingPathComponent(inc.name))
                try? FileManager.default.moveItem(at: inc.temp, to: final)
            }
            self.queue.async {
                self.onLog?("files: received \(final.lastPathComponent) → \(final.path)")
                self.onProgress?(final.lastPathComponent, 1, true, true)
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
