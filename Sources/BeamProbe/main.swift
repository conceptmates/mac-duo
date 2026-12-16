import Foundation
import Network
import BeamCore
// Test client.
//   BeamProbe <host-ip> <code> [seconds]                 connect by IP (LAN or Tailscale)
//   BeamProbe browse <code> <lan|direct|any> [seconds]   find via Bonjour, connect over that link
let a = CommandLine.arguments
let q = DispatchQueue(label: "probe")
var frames = 0, keys = 0, bytes = 0, formats = 0
var t0 = Date()
var first: TimeInterval?
var conn: FramedConnection?
var files: FileTransfer?
var sendStart = Date()
var rtts: [Double] = []
var arrivals: [Double] = []
var pingTimer: DispatchSourceTimer?

func run(_ endpoint: NWEndpoint, code: String, link: Beam.Link, interface: NWInterface? = nil) {
    t0 = Date()
    let c = FramedConnection(NWConnection(to: endpoint, using: Beam.parameters(code: code, link: link, interface: interface)), queue: q)
    conn = c
    c.onState = { st in
        print(String(format: "%.0fms", Date().timeIntervalSince(t0) * 1000), "state:", st)
        if case .ready = st {
            if let p = c.connection.currentPath { print("path:", p.availableInterfaces.map { "\($0.name)(\($0.type))" }, "local:", p.localEndpoint.map { "\($0)" } ?? "-", "remote:", p.remoteEndpoint.map { "\($0)" } ?? "-") }
            // --extend W H [scale]: ask for a virtual display of that pixel size (like a viewer would); --main makes it the host's main one
            if let i = a.firstIndex(of: "--extend"), a.count > i + 2, let w = Int(a[i+1]), let h = Int(a[i+2]) {
                let sc = a.count > i + 3 ? Int(a[i+3]) ?? 1 : 1
                let req = DisplayRequest(extend: true, main: a.contains("--main"), pixelWidth: w, pixelHeight: h, pointWidth: w / sc, pointHeight: h / sc,
                                         mmWidth: 0, mmHeight: 0, fps: 60, viewerID: "probe-\(w)x\(h)", viewerName: "BeamProbe")
                c.send(.displayRequest, req.data)
                print("asked for own display \(w)x\(h) px @\(sc)x")
            }
            c.send(.keyframeRequest, Data())
            // --send <path> [path…]: transfer files/folders to the host
            if let i = a.firstIndex(of: "--send") {
                let paths = a[(i+1)...].prefix { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) }
                let ft = FileTransfer(queue: q)
                ft.send = { t, d in c.send(t, d) }
                ft.onLog = { print($0) }
                ft.onStatus = { st in
                    if st.state == .running { print("  \(st.title) — \(st.detail)") }
                    else if st.state == .done { print(String(format: "DONE %@ in %.2f s", st.name, Date().timeIntervalSince(sendStart))) }
                    else if !st.isActive { print("END \(st.title)") }
                }
                files = ft
                sendStart = Date()
                ft.sendFiles(paths)
            }
            // 20 pings/s for RTT stats
            let t = DispatchSource.makeTimerSource(queue: q)
            t.schedule(deadline: .now() + 0.2, repeating: 0.05)
            t.setEventHandler { var w = ByteWriter(); w.u64(DispatchTime.now().uptimeNanoseconds); c.send(.ping, w.data) }
            t.resume(); pingTimer = t
            // --mouse X Y: move the host pointer to a normalized position (0…1)
            if let i = a.firstIndex(of: "--mouse"), a.count > i + 2, let x = Float(a[i+1]), let y = Float(a[i+2]) {
                var w = ByteWriter(); w.u8(InputKind.move.rawValue); w.f32(x); w.f32(y)
                c.send(.input, w.data)
                print("sent mouse move to", x, y)
            }
        }
        if case .failed = st { exit(2) }
    }
    c.onMessage = { t, d in
        switch t {
        case .format:
            formats += 1
            var r = ByteReader(d)
            if formats == 1, let _ = try? r.u8(), let w = try? r.u32(), let h = try? r.u32() { print("stream size: \(w)x\(h)") }
        case .hostAddress:
            print("host address:", HostAddress(d).map { "\($0.name) port \($0.port) tailscale \($0.tailscale)" } ?? "unreadable")
        case .hostNotice:
            print("host says:", String(decoding: d, as: UTF8.self))
        case .fileOffer, .fileChunk, .fileAck, .fileDone, .fileCancel:
            files?.handle(t, d)
        case .pong:
            var rd = ByteReader(d)
            if let sent = try? rd.u64() { rtts.append(Double(DispatchTime.now().uptimeNanoseconds &- sent) / 1e6) }
        case .frame:
            if d.count > 5 { c.send(.frameAck, d.subdata(in: d.startIndex + 1 ..< d.startIndex + 5)) }
            arrivals.append(Date().timeIntervalSince1970 * 1000)
            frames += 1; bytes += d.count; if d.first == 1 { keys += 1 }; if first == nil { first = Date().timeIntervalSince(t0) }
        default: break
        }
    }
    c.start()
}

let browse = a[1] == "browse"
let code = browse ? a[2] : a[2]
let link = browse ? (Beam.Link(rawValue: a[3]) ?? .any) : .lan
let secsArg = a.count > (browse ? 4 : 3) ? a[browse ? 4 : 3] : "5"
let secs = Double(secsArg) ?? 5

if browse {
    let bp = NWParameters.tcp
    bp.includePeerToPeer = link != .lan
    let b = NWBrowser(for: .bonjour(type: Beam.serviceType, domain: nil), using: bp)
    b.browseResultsChangedHandler = { results, _ in
        guard conn == nil, let r = results.first else { return }
        print("found:", r.endpoint, "interfaces:", r.interfaces.map(\.name))
        let awdl = r.interfaces.first { $0.name.hasPrefix("awdl") }
        if link == .direct && awdl == nil { return } // wait until it shows up on the direct link
        run(r.endpoint, code: code, link: link, interface: link == .direct ? awdl : nil)
    }
    b.start(queue: q)
} else {
    let far = Tailscale.resolve(a[1])
    run(.hostPort(host: .init(far ?? a[1]), port: .init(rawValue: Beam.defaultPort)!), code: code, link: far != nil ? .tailscale : .lan)
}

q.asyncAfter(deadline: .now() + secs) {
    let sr = rtts.sorted()
    if !sr.isEmpty {
        func pct(_ p: Double) -> Double { sr[min(sr.count - 1, Int(Double(sr.count) * p))] }
        print(String(format: "ping n=%d  min %.1f  median %.1f  p95 %.1f  max %.1f ms", sr.count, sr[0], pct(0.5), pct(0.95), sr.last!))
    }
    if arrivals.count > 2 {
        let gaps = zip(arrivals.dropFirst(), arrivals).map { $0 - $1 }.sorted()
        let span = (arrivals.last! - arrivals.first!) / 1000
        func g(_ p: Double) -> Double { gaps[min(gaps.count - 1, Int(Double(gaps.count) * p))] }
        print(String(format: "fps %.1f  frame gap median %.1f  p95 %.1f  max %.1f ms  (gaps >50ms: %d)",
                     Double(arrivals.count - 1) / span, g(0.5), g(0.95), gaps.last!, gaps.filter { $0 > 50 }.count))
    }
    if let f = first, secs > f { print(String(format: "video bitrate %.1f Mbps", Double(bytes) * 8 / (secs - f) / 1e6)) }
    print("formats=\(formats) frames=\(frames) keyframes=\(keys) KB=\(bytes/1024) firstFrame=\(first.map { String(format: "%.0fms", $0*1000) } ?? "none")")
    exit(frames > 0 ? 0 : 1)
}
dispatchMain()
