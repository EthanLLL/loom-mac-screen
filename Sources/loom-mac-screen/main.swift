import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

// loom-mac-screen: this Mac's screen as H.264, and its mouse and keyboard, on
// one TCP port on loopback, for Loom's Connect. Loom reaches the port through
// loom-node — directly over WebRTC when the networks allow, relayed by Loom
// otherwise — and knows nothing about video; the page decodes it with
// WebCodecs. The protocol is in Wire.swift.
//
// Started by launchd when something connects (the LaunchAgent's Sockets, see
// install.sh), so it holds no permission prompt or capture open while unused,
// and gone again a while after the last viewer leaves. Launched by launchd from
// a signed app, Screen Recording and Accessibility are its own, granted once.
//
//   loom-mac-screen                launchd's socket "Listeners"
//   loom-mac-screen --listen 5960  its own, to try it by hand
//   … --phone                      the phone's desktop (Desk.swift), on 5961

let port: UInt16 = 5960
// Soon after the last viewer: ending is what takes the virtual display away (Capture.swift).
let idleExit: TimeInterval = 5
// The phone's windows go back when it ends: longer, for a phone that slept or a line that changed.
let phoneExit: TimeInterval = 120

func log(_ message: String) {
    FileHandle.standardError.write(Data("\(Date()) \(message)\n".utf8))
}

@_silgen_name("launch_activate_socket")
func launchActivateSocket(_ name: UnsafePointer<CChar>, _ fds: UnsafeMutablePointer<UnsafeMutablePointer<Int32>?>, _ count: UnsafeMutablePointer<Int>) -> Int32

func launchdListeners() -> [Int32] {
    var fds: UnsafeMutablePointer<Int32>?
    var count = 0
    guard launchActivateSocket("Listeners", &fds, &count) == 0, let fds else { return [] }
    defer { free(fds) }
    return (0..<count).map { fds[$0] }
}

func listen(on port: UInt16) -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard bound == 0, Darwin.listen(fd, 8) == 0 else {
        log("cannot listen on 127.0.0.1:\(port): \(String(cString: strerror(errno)))")
        exit(1)
    }
    return fd
}

signal(SIGPIPE, SIG_IGN)

// `--hold-display W H`: nothing but the phone's virtual display of that size
// in points, for as long as stdin stays open (the process that asked, alive);
// see Capture.hold.
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--hold-display",
   let w = Int(CommandLine.arguments[2]), let h = Int(CommandLine.arguments[3]) {
    VirtualDisplay.product = VirtualDisplay.phones
    guard let display = VirtualDisplay(width: w, height: h) else {
        log("holder: no \(w)x\(h) display")
        exit(1)
    }
    display.aside()
    Thread.detachNewThread {
        _ = FileHandle.standardInput.readDataToEndOfFile()
        log("holder: display \(display.id) let go")
        exit(0)
    }
    dispatchMain()
}

// `--phone`: the phone's desktop (Desk.swift), on a port of its own that
// only the screen's process dials, for a viewer that asks (Wire.phone).
let phone = CommandLine.arguments.contains("--phone")
if phone { VirtualDisplay.product = VirtualDisplay.phones }
let args = CommandLine.arguments.filter { $0 != "--phone" }
let byHand = args.count == 3 && args[1] == "--listen"
let listeners = byHand ? [listen(on: UInt16(args[2]) ?? port)] : launchdListeners()
guard !listeners.isEmpty else {
    log("no socket from launchd; run with --listen PORT to try it by hand")
    exit(1)
}

// Asked once, at the first launch; macOS remembers the answer for this app.
if !AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) {
    log("Accessibility is not allowed yet: the mouse and keyboard won't reach this Mac")
}

let server = Server()
/// Before the process ends: the phone's windows back in their places.
var whenLeft: () -> Void = {}
var atEnd: DispatchSourceSignal?
let encoder = Encoder { server.send(frame: $0) }
let capture = Capture(encoder: encoder) { server.send(error: $0) }
capture.report = { server.tally() }
let input = Input { capture.displayID }
let inputQueue = DispatchQueue(label: "input", qos: .userInteractive)

server.onFirst = { capture.start() }
server.onKeyframe = { capture.keyframe() }
server.onBehind = { capture.behind() }
server.onInput = { data in inputQueue.async { input.handle(data) } }
server.onSettings = { data in
    guard let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
    // Narrow unless a viewer says otherwise; viewers before "line" said
    // `narrow: false` on the Mac's own network.
    let size = (m["width"] as? Int).flatMap { w in (m["height"] as? Int).map { (width: w, height: $0) } }
    // Before the line, which is what lets a start under way go on.
    if phone, let size { capture.setPhone(width: size.width, height: size.height) }
    let line = (m["line"] as? String).flatMap(Capture.Line.init(rawValue:))
    capture.setLine(line ?? (m["narrow"] as? Bool == false ? .lan : .narrow))
    if !phone, let size { capture.setSize(width: size.width, height: size.height) }
}
server.onLast = {
    capture.stop()
    inputQueue.async { input.releaseAll() }
    guard !byHand else { return }
    let wait = phone ? phoneExit : idleExit
    DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
        if server.count == 0 {
            whenLeft()
            log("no viewers for \(Int(wait))s; exiting")
            exit(0)
        }
    }
}

if phone {
    // For the pointer's shape, which only an app may ask for (Desk.beam).
    _ = NSApplication.shared
    let desk = Desk()
    desk.tell = { server.send(desk: $0) }
    desk.show = { capture.show($0) }
    desk.display = { capture.showing }
    server.onAsk = { desk.handle($0) }
    server.onJoin = { server.send(desk: ["t": "hello"]) }
    // Keys and text only: the pointer is the desk's to borrow.
    server.onInput = { data in
        inputQueue.async {
            guard let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let t = m["t"] as? String, ["key", "text", "release"].contains(t) else { return }
            let chord = ["Meta", "Control", "Alt"].contains { (m["code"] as? String ?? "").hasPrefix($0) }
            if chord, m["down"] as? Bool != false { desk.hold(true) }
            defer { if chord, m["down"] as? Bool == false { desk.hold(false) } }
            // A key comes up where it went down, even if that closed the window: never left held.
            if t != "release", m["down"] as? Bool != false {
                let to = desk.typing
                guard to.pid != 0 else { return }
                input.target = to.front ? nil : to.pid
            }
            input.handle(data)
        }
    }
    whenLeft = { desk.queue.sync { desk.clear() } }
    signal(SIGTERM, SIG_IGN)
    let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    term.setEventHandler { whenLeft(); exit(0) }
    term.resume()
    atEnd = term
} else {
    server.phonePort = UInt16(ProcessInfo.processInfo.environment["LOOM_PHONE_PORT"] ?? "") ?? port + 1
}
log(phone ? "the phone's desktop ready" : "loom-mac-screen ready")
// Last: a viewer may be waiting already, and its first word is only heard with everything above in place.
for fd in listeners { server.serve(fd) }
dispatchMain()
