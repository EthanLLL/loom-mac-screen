import AppKit
import ApplicationServices
import Foundation

@_silgen_name("_AXUIElementGetWindow")
private func axWindowID(_ e: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// A desktop for a phone (`--phone`): a display of its own beside the Mac's,
/// on it one window at a time, made as wide as a phone reads well. The page
/// draws the rest itself (the icons, the switcher), so nothing of the Mac's
/// own desktop changes: a window comes over when its app is opened on the
/// phone and goes back to where it was when another is, or the phone leaves.
///
/// The Mac has one pointer and one front app, and most apps take a click
/// only as the front one. So a tap borrows both; with someone at the Mac
/// (`present`) they are given back at once, or once a menu the tap opened
/// has closed. Typing needs neither: it goes to the app by its pid.
///
///   phone → Mac (Wire.ask), JSON
///     {t:"apps"}                    the list, answered {t:"apps", apps:[{id,name,rev,kind,running}]}
///     {t:"icons", ids}              answered {t:"icon", id, rev, png} each
///     {t:"open", id, window?}       answered {t:"shown", …}, or {t:"failed", id, message}
///     {t:"tap", x, y, b, n}         b: 0 left, 2 right; n: which click of a double one
///     {t:"touch", n, x, y}          a finger is down there: answered {t:"field", n, on, at?}
///     {t:"scroll", x, y, dx, dy}    points, the DOM's sign
///     {t:"drag", p:"down"|"move"|"up", x, y}
///     {t:"home"}                    the window back to the computer
///     {t:"leave"}                   the same, and nobody is coming back
///   Mac → phone (Wire.desk)
///     {t:"shown", id, title, window, windows:[{id,title}], width, height}
///     {t:"gone", id}                its last window was closed
///     {t:"field", n, on, at?}       whether that is a place to type in, and which part of the
///                                   window it is ([x, y, w, h], 0…1); no `on` when it can't be told
///     {t:"typing", on, here}        after a tap: whether typing now goes into something, and
///                                   whether the tap was on it
final class Desk {
    let queue = DispatchQueue(label: "desk", qos: .userInteractive)
    /// To the phone.
    var tell: ([String: Any]) -> Void = { _ in }
    /// The part of the display to show, in its own points.
    var show: (CGRect) -> Void = { _ in }
    /// The phone's display, once it is up.
    var display: () -> CGDirectDisplayID? = { nil }

    /// What a window is made to on the phone: this wide, as tall as the display.
    static let width: CGFloat = 600

    private struct Shown {
        let element: AXUIElement
        let id: CGWindowID
        let pid: pid_t
        /// Where it was, to go back to; nil for one that came up on the phone.
        let home: CGRect?
        let minimized: Bool
    }

    private var app: (id: String, pid: pid_t)?
    /// The app's windows on the phone, the one in use last: a dialog, say, over the window it is about.
    private var stack: [Shown] = []
    private var known: Set<CGWindowID> = []
    private var region = CGRect.zero
    private var timer: DispatchSourceTimer?
    private var opening = 0

    // MARK: Apps

    private struct App { let id, name, path, rev, kind: String }

    private func installed() -> [App] {
        let fm = FileManager.default
        var out: [App] = [], seen: Set<String> = []
        let dirs = ["/Applications", NSHomeDirectory() + "/Applications", "/System/Applications", "/System/Applications/Utilities"]
        var paths = ["/System/Library/CoreServices/Finder.app", "/System/Cryptexes/App/System/Applications/Safari.app"]
        for d in dirs {
            for f in (try? fm.contentsOfDirectory(atPath: d)) ?? [] {
                if f.hasSuffix(".app") { paths.append(d + "/" + f) }
            }
        }
        for p in paths {
            guard let b = Bundle(path: p), let id = b.bundleIdentifier, !seen.contains(id) else { continue }
            // No windows of their own: agents, and this program.
            if b.object(forInfoDictionaryKey: "LSUIElement") as? Bool == true || b.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool == true { continue }
            seen.insert(id)
            let name = fm.displayName(atPath: p).replacingOccurrences(of: ".app", with: "")
            let at = (try? fm.attributesOfItem(atPath: p)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            out.append(App(id: id, name: name, path: p, rev: String(Int(at)),
                           kind: (b.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String ?? "").replacingOccurrences(of: "public.app-category.", with: "")))
        }
        return out
    }

    private func running(_ id: String) -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { !$0.isTerminated }
    }

    private func icon(_ path: String) -> String? {
        let px = 160
        guard let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let c = NSGraphicsContext(bitmapImageRep: r) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = c
        NSWorkspace.shared.icon(forFile: path).draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        return r.representation(using: .png, properties: [:])?.base64EncodedString()
    }

    // MARK: Asked by the phone

    func handle(_ data: Data) {
        guard let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let t = m["t"] as? String else { return }
        queue.async { self.act(t, m) }
    }

    private func act(_ t: String, _ m: [String: Any]) {
        switch t {
        case "apps":
            tell(["t": "apps", "apps": installed().map { ["id": $0.id, "name": $0.name, "rev": $0.rev, "kind": $0.kind, "running": !running($0.id).isEmpty] }])
            if let current = stack.last { told(current) }
        case "icons":
            let want = Set(m["ids"] as? [String] ?? [])
            for a in installed() where want.contains(a.id) {
                if let png = icon(a.path) { tell(["t": "icon", "id": a.id, "rev": a.rev, "png": png]) }
            }
        case "open":
            if let id = m["id"] as? String { open(id, window: (m["window"] as? Int).map { CGWindowID($0) }) }
        case "home", "leave":
            clear()
        case "tap":
            if let p = point(m) { tap(p, m["b"] as? Int ?? 0, m["n"] as? Int ?? 1) }
        case "touch":
            if let p = point(m), let n = m["n"] as? Int { touch(p, n) }
        case "scroll":
            if let p = point(m) { scroll(p, m["dx"] as? Double ?? 0, m["dy"] as? Double ?? 0) }
        case "drag":
            if let p = point(m), let phase = m["p"] as? String { drag(phase, p) }
        default: break
        }
    }

    // MARK: Windows

    private func value<T>(_ e: AXUIElement, _ key: String) -> T? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success ? v as? T : nil
    }

    private func frame(_ e: AXUIElement) -> CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, "AXPosition" as CFString, &p) == .success, let p,
              AXUIElementCopyAttributeValue(e, "AXSize" as CFString, &s) == .success, let s else { return nil }
        var r = CGRect.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &r.origin)
        AXValueGetValue(s as! AXValue, .cgSize, &r.size)
        return r
    }

    private func move(_ e: AXUIElement, _ p: CGPoint) {
        var p = p
        AXUIElementSetAttributeValue(e, "AXPosition" as CFString, AXValueCreate(.cgPoint, &p)!)
    }

    private func resize(_ e: AXUIElement, _ s: CGSize) {
        var s = s
        AXUIElementSetAttributeValue(e, "AXSize" as CFString, AXValueCreate(.cgSize, &s)!)
    }

    private func set(_ e: AXUIElement, _ key: String, _ on: Bool) {
        AXUIElementSetAttributeValue(e, key as CFString, on ? kCFBooleanTrue : kCFBooleanFalse)
    }

    private func id(_ e: AXUIElement) -> CGWindowID {
        var id: CGWindowID = 0
        return axWindowID(e, &id) == .success ? id : 0
    }

    /// An app's windows a person would call windows, the one in front first.
    private func windows(_ pid: pid_t) -> [(element: AXUIElement, id: CGWindowID)] {
        let e = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(e, 1)
        let all: [AXUIElement] = value(e, "AXWindows") ?? []
        return all.compactMap { w in
            let sub: String = value(w, "AXSubrole") ?? ""
            guard sub == "AXStandardWindow" || sub == "AXDialog", let f = frame(w), f.width > 60, f.height > 60 else { return nil }
            let n = id(w)
            return n == 0 ? nil : (w, n)
        }
    }

    private func open(_ bundle: String, window: CGWindowID?) {
        opening += 1
        let mine = opening
        if app?.id == bundle, let last = stack.last, window == nil || window == last.id, frame(last.element) != nil { return told(last) }
        clear()
        // Some come to the front when opened or moved: what was there returns.
        notice()
        borrowed = (CGEvent(source: nil)?.location ?? .zero, front())
        if let found = pick(bundle, window) { return begin(bundle, found.pid, found.element, found.id) }
        guard let a = installed().first(where: { $0.id == bundle }) else { return tell(["t": "failed", "id": bundle, "message": "not installed"]) }
        // Not in front: it opens its window (or opens one again) and the
        // Mac's front app stays the front one, for an app that behaves.
        let c = NSWorkspace.OpenConfiguration()
        c.activates = false
        c.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: a.path), configuration: c) { _, error in
            if let error { log("cannot open \(bundle): \(error)") }
        }
        wait(bundle, mine, 60)
    }

    private func wait(_ bundle: String, _ mine: Int, _ left: Int) {
        queue.asyncAfter(deadline: .now() + 0.2) {
            guard self.opening == mine else { return }
            if let found = self.pick(bundle, nil) { return self.begin(bundle, found.pid, found.element, found.id) }
            if left == 0 { return self.tell(["t": "failed", "id": bundle, "message": "no window"]) }
            self.wait(bundle, mine, left - 1)
        }
    }

    /// The window asked for, or the app's front one. An app may run more than
    /// once (a Chrome a profile): the one whose window is nearest the front.
    private func pick(_ bundle: String, _ window: CGWindowID?) -> (pid: pid_t, element: AXUIElement, id: CGWindowID)? {
        let all = running(bundle).flatMap { a in windows(a.processIdentifier).map { (pid: a.processIdentifier, element: $0.element, id: $0.id) } }
        if let window { return all.first { $0.id == window } }
        let order = listed(onScreen: false).compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
        let rank = { (w: CGWindowID) in order.firstIndex(of: w) ?? .max }
        let lively = all.filter { (value($0.element, "AXMinimized") as Bool?) != true }
        return (lively.isEmpty ? all : lively).min { rank($0.id) < rank($1.id) }
    }

    private func listed(onScreen: Bool) -> [[String: Any]] {
        CGWindowListCopyWindowInfo(onScreen ? [.optionOnScreenOnly] : [.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    }

    private func begin(_ bundle: String, _ pid: pid_t, _ e: AXUIElement, _ id: CGWindowID) {
        app = (bundle, pid)
        known = Set(windows(pid).map(\.id))
        place(e, id, pid, own: false)
        tell(page: true)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.4, repeating: 0.4)
        t.setEventHandler { self.look() }
        t.resume()
        timer = t
    }

    /// Onto the phone's display, against its right edge: menus that would run
    /// past a phone's edge then turn back, as at a screen's own.
    private func place(_ e: AXUIElement, _ id: CGWindowID, _ pid: pid_t, own: Bool) {
        guard let d = display(), let was = frame(e) else { return tell(["t": "failed", "id": app?.id ?? "", "message": "no display"]) }
        let b = CGDisplayBounds(d)
        let small = value(e, "AXMinimized") as Bool? ?? false
        if small { set(e, "AXMinimized", false) }
        if value(e, "AXFullScreen") as Bool? == true {
            set(e, "AXFullScreen", false)
            usleep(900_000)
        }
        let s = Shown(element: e, id: id, pid: pid, home: own ? nil : was, minimized: small)
        stack.append(s)
        // Over first, then its size (a size is held to the display it is on), then to the edge by the size it took.
        let top = b.minY + 30
        move(e, CGPoint(x: b.maxX - Self.width, y: top))
        if !own { resize(e, CGSize(width: Self.width, height: b.maxY - top)) }
        settle(s, b, 8)
        AXUIElementPerformAction(e, "AXRaise" as CFString)
        fit()
        told(s)
        queue.asyncAfter(deadline: .now() + 0.3) { self.settleMenu() }
    }

    /// Waits for the window to be the size it will be, and puts it at the edge.
    private func settle(_ s: Shown, _ b: CGRect, _ tries: Int) {
        var last = CGRect.zero
        for _ in 0..<tries {
            usleep(60_000)
            guard let f = frame(s.element) else { return }
            if f == last { break }
            last = f
        }
        guard let f = frame(s.element) else { return }
        let x = max(b.minX, b.maxX - f.width)
        if abs(f.minX - x) > 1 {
            move(s.element, CGPoint(x: x, y: f.minY))
            usleep(60_000)
        }
    }

    /// The region is the window, where it now is.
    private func fit() {
        guard let s = stack.last, let d = display(), let f = frame(s.element) else { return }
        let b = CGDisplayBounds(d)
        let r = f.intersection(b).integral
        guard !r.isEmpty, r != region else { return }
        region = r
        show(r.offsetBy(dx: -b.minX, dy: -b.minY))
        log("phone shows window \(s.id) of \(app?.id ?? "?"), \(Int(r.width))x\(Int(r.height)) points")
    }

    private func told(_ s: Shown) {
        guard let app else { return }
        let all = running(app.id).flatMap { windows($0.processIdentifier) }
        tell(["t": "shown", "id": app.id, "title": value(s.element, "AXTitle") as String? ?? "", "window": Int(s.id),
              "windows": all.map { ["id": Int($0.id), "title": value($0.element, "AXTitle") as String? ?? ""] },
              "width": Int(region.width), "height": Int(region.height)])
    }

    /// Now and then: a window the app has just opened comes to the phone, one
    /// that closed uncovers the one before, and one that changed is fitted.
    private func look() {
        notice()
        guard let app, !stack.isEmpty else { return }
        let now = windows(app.pid)
        let ids = Set(now.map(\.id))
        // An app too busy to answer has closed nothing.
        if now.isEmpty, NSRunningApplication(processIdentifier: app.pid)?.isTerminated == false,
           listed(onScreen: false).contains(where: { $0[kCGWindowNumber as String] as? CGWindowID == stack.last?.id }) { return }
        let before = stack.count
        stack.removeAll { !ids.contains($0.id) }
        if stack.isEmpty {
            tell(["t": "gone", "id": app.id])
            return clear()
        }
        if let new = now.first(where: { !known.contains($0.id) }) {
            known.insert(new.id)
            return place(new.element, new.id, app.pid, own: true)
        }
        let r = region
        fit()
        if stack.count != before || region != r, let s = stack.last { told(s) }
        if menu != nil, !menuOpen() { menu = nil; giveBack() }
    }

    /// Every window back where it was, and the pointer and front app with them.
    func clear() {
        timer?.cancel()
        timer = nil
        // Before anything moves: a browser asked for its page glides its windows about.
        tell(page: false)
        for s in stack.reversed() {
            guard let h = s.home ?? main(s.element) else { continue }
            // More than once for a window that moves in its own time, or was held to the phone's size.
            for _ in 0..<6 {
                move(s.element, h.origin)
                resize(s.element, h.size)
                move(s.element, h.origin)
                guard let f = frame(s.element) else { break }
                if abs(f.minX - h.minX) + abs(f.minY - h.minY) + abs(f.width - h.width) + abs(f.height - h.height) < 3 { break }
                usleep(100_000)
            }
            if s.minimized { set(s.element, "AXMinimized", true) }
        }
        stack = []
        known = []
        app = nil
        region = .zero
        menu = nil
        typed = nil
        giveBack(all: true)
    }

    /// Where a window that was born on the phone goes: the middle of the Mac's screen.
    private func main(_ e: AXUIElement) -> CGRect? {
        guard let f = frame(e) else { return nil }
        let b = CGDisplayBounds(CGMainDisplayID())
        return CGRect(x: b.midX - f.width / 2, y: max(b.minY + 40, b.midY - f.height / 2), width: f.width, height: f.height)
    }

    // MARK: The pointer, borrowed

    private let source: CGEventSource? = {
        let s = CGEventSource(stateID: .hidSystemState)
        s?.localEventsSuppressionInterval = 0
        return s
    }()
    private var borrowed: (pointer: CGPoint, front: pid_t)?
    private var posted = ProcessInfo.processInfo.systemUptime
    private var other = -Double.infinity
    private var menu: Void?
    private var scrolling: DispatchWorkItem?

    /// Whether someone else used the Mac's mouse or keys lately: at the desk,
    /// or through Loom's picture of its desktop.
    private var present: Bool { ProcessInfo.processInfo.systemUptime - other < 120 }

    /// An event later than the last one posted here is someone else's.
    private func notice() {
        let ago = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        let at = ProcessInfo.processInfo.systemUptime - ago
        if at > posted + 0.3 { other = max(other, at) }
    }

    private func point(_ m: [String: Any]) -> CGPoint? {
        guard let x = m["x"] as? Double, let y = m["y"] as? Double, !region.isEmpty else { return nil }
        return CGPoint(x: region.minX + min(max(x, 0), 1) * (region.width - 1), y: region.minY + min(max(y, 0), 1) * (region.height - 1))
    }

    func front() -> pid_t {
        var v: CFTypeRef?
        var pid: pid_t = 0
        if AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), "AXFocusedApplication" as CFString, &v) == .success, let v {
            AXUIElementGetPid(v as! AXUIElement, &pid)
        }
        if pid != 0 { return pid }
        return listed(onScreen: true).first { ($0[kCGWindowLayer as String] as? Int) == 0 }?[kCGWindowOwnerPID as String] as? pid_t ?? 0
    }

    /// Where typing goes: to the app on the phone by its pid when it is not
    /// the front one; 0 when nothing is on the phone.
    var typing: (pid: pid_t, front: Bool) {
        queue.sync { app.map { ($0.pid, front() == $0.pid) } ?? (0, false) }
    }

    /// A shortcut's ⌘, ⌃ or ⌥ going down and up: an app behind has no window
    /// for one to act on, so it is in front for as long.
    func hold(_ down: Bool) {
        queue.sync {
            if down {
                guard let app else { return }
                notice()
                if borrowed == nil { borrowed = (CGEvent(source: nil)?.location ?? .zero, front()) }
                if front() != app.pid { bring(app.pid) }
            } else {
                posted = ProcessInfo.processInfo.systemUptime
                queue.asyncAfter(deadline: .now() + 0.2) { self.settleMenu() }
            }
        }
    }

    private func bring(_ pid: pid_t) {
        if let s = stack.last { AXUIElementPerformAction(s.element, "AXRaise" as CFString) }
        set(AXUIElementCreateApplication(pid), "AXFrontmost", true)
        for _ in 0..<15 where front() != pid { usleep(20_000) }
        usleep(30_000)
    }

    /// A menu goes away with its app's place in front, so it keeps that while open.
    private func settleMenu() {
        if menuOpen() { menu = () } else { menu = nil; giveBack() }
    }

    /// Whose window is on top there. A click lands on whatever it is, so
    /// anything but the phone's own app gets none.
    private func owner(_ p: CGPoint) -> pid_t {
        for w in listed(onScreen: true) {
            guard let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.contains(p),
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  // The pointer itself is a window, WindowServer's.
                  w[kCGWindowOwnerName as String] as? String != "Window Server" else { continue }
            return w[kCGWindowOwnerPID as String] as? pid_t ?? 0
        }
        return 0
    }

    private func borrow(_ p: CGPoint, click: Bool = true) -> Bool {
        guard let app else { return false }
        notice()
        if borrowed == nil { borrowed = (CGEvent(source: nil)?.location ?? .zero, front()) }
        // In front before the click: most windows take the first click on them
        // behind as only that. The wheel needs it just when something covers.
        if (click && front() != app.pid) || owner(p) != app.pid {
            bring(app.pid)
        }
        guard owner(p) == app.pid || menuOpen() else {
            log("something of pid \(owner(p)) covers the phone's window; no click sent")
            giveBack()
            return false
        }
        return true
    }

    private func post(_ type: CGEventType, _ p: CGPoint, _ b: CGMouseButton = .left, clicks: Int = 1) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: b) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        e.post(tap: .cghidEventTap)
        posted = ProcessInfo.processInfo.systemUptime
    }

    private func tap(_ p: CGPoint, _ b: Int, _ n: Int) {
        guard borrow(p) else { return }
        post(.mouseMoved, p)
        usleep(15_000)
        let here = b == 0 ? field(p, under: true).on : nil
        post(b == 2 ? .rightMouseDown : .leftMouseDown, p, b == 2 ? .right : .left, clicks: n)
        usleep(25_000)
        post(b == 2 ? .rightMouseUp : .leftMouseUp, p, b == 2 ? .right : .left, clicks: n)
        queue.asyncAfter(deadline: .now() + 0.12) { self.settleMenu() }
        guard b == 0 else { return }
        if here == true { typed = p }
        // Once the app has taken the click in.
        queue.asyncAfter(deadline: .now() + 0.18) {
            guard self.app != nil else { return }
            self.tell(["t": "typing", "on": self.typing(after: p), "here": here == true])
        }
    }

    // MARK: Places to type in

    /// Where the last tap on one was.
    private var typed: CGPoint?
    /// The app was asked to describe its page, and was not by anyone else.
    private var described = false

    private static let fields: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]
    /// What an app that says nothing of its insides has under any point of them.
    private static let blank: Set<String> = ["AXWindow", "AXScrollArea", "AXUnknown"]
    /// Their text takes typing though it can't be set.
    private static let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2"]
    private static let browsers = ["com.google.Chrome", "org.chromium.Chromium", "com.microsoft.edgemac", "com.brave.Browser", "com.vivaldi.Vivaldi", "company.thebrowser.Browser"]

    /// Chromium tells of what is in a page only once asked to, a couple of
    /// seconds later; asked while on the phone, as it slows long pages.
    private func tell(page on: Bool) {
        guard let app, on || described else { return }
        let e = AXUIElementCreateApplication(app.pid)
        if Self.browsers.contains(where: { app.id == $0 || app.id.hasPrefix($0 + ".") }) {
            // It says it can't, and does.
            if on, value(e, "AXEnhancedUserInterface") as Bool? == true { return }
            set(e, "AXEnhancedUserInterface", on)
            described = on
        } else if AXUIElementSetAttributeValue(e, "AXManualAccessibility" as CFString, on ? kCFBooleanTrue : kCFBooleanFalse) == .success {
            described = on
        }
    }

    /// The place to type in that `e` is or is part of; an answer of nil from
    /// one whose app does not say.
    private func field(of e: AXUIElement) -> (on: Bool?, at: CGRect?) {
        var at: AXUIElement? = e
        for depth in 0..<8 {
            guard let x = at, let role: String = value(x, "AXRole") else { return (depth == 0 ? nil : false, nil) }
            if Self.fields.contains(role) {
                var can: DarwinBoolean = false
                AXUIElementIsAttributeSettable(x, "AXValue" as CFString, &can)
                return (can.boolValue && value(x, "AXEnabled") as Bool? != false || Self.terminals.contains(app?.id ?? ""), frame(x))
            }
            if depth == 0, Self.blank.contains(role) { return (nil, nil) }
            if role == "AXWindow" || role == "AXWebArea" { break }
            at = value(x, "AXParent")
        }
        return (false, nil)
    }

    /// Whether `p` is a place to type in. An app that does not say is told by
    /// its pointer turning into a beam, when that is there (`under`).
    private func field(_ p: CGPoint, under: Bool) -> (on: Bool?, at: CGRect?) {
        guard let app else { return (nil, nil) }
        let e = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(e, 0.3)
        var hit: AXUIElement?
        AXUIElementCopyElementAtPosition(e, Float(p.x), Float(p.y), &hit)
        if let hit {
            let said = field(of: hit)
            if said.on != nil { return said }
        }
        return (under ? Self.beam : nil, nil)
    }

    private static var beam: Bool {
        guard let c = NSCursor.currentSystem else { return false }
        return c.image.size == NSCursor.iBeam.image.size && c.hotSpot == NSCursor.iBeam.hotSpot
    }

    /// Answered while the finger is still down: the phone may bring its
    /// keyboard up only as it lifts.
    private func touch(_ p: CGPoint, _ n: Int) {
        var said = field(p, under: false)
        if said.on == nil, let app {
            notice()
            // The pointer has to be there. Not taken from someone at the Mac for this alone.
            if !present || front() == app.pid, borrow(p) {
                post(.mouseMoved, p)
                usleep(12_000)
                said.on = Self.beam
                if present { queue.asyncAfter(deadline: .now() + 0.4) { if self.scrolling == nil { self.settleMenu() } } }
            }
        }
        var m: [String: Any] = ["t": "field", "n": n]
        if let on = said.on { m["on"] = on }
        if said.on == true, let r = said.at, region.width > 0, region.height > 0 {
            m["at"] = [(r.minX - region.minX) / region.width, (r.minY - region.minY) / region.height, r.width / region.width, r.height / region.height]
        }
        tell(m)
    }

    private func typing(after p: CGPoint) -> Bool {
        guard let app else { return false }
        if let f: AXUIElement = value(AXUIElementCreateApplication(app.pid), "AXFocusedUIElement"), let on = field(of: f).on { return on }
        // Not said: what is beside or below the field (its send button) leaves it as it is.
        guard let typed else { return false }
        return p.y > typed.y - 120
    }

    private func drag(_ phase: String, _ p: CGPoint) {
        switch phase {
        case "down":
            guard borrow(p) else { return }
            dragging = true
            post(.mouseMoved, p)
            usleep(15_000)
            post(.leftMouseDown, p)
        case "move": if dragging { post(.leftMouseDragged, p) }
        default:
            guard dragging else { return }
            dragging = false
            post(.leftMouseUp, p)
            queue.asyncAfter(deadline: .now() + 0.1) { self.giveBack() }
        }
    }
    private var dragging = false

    /// The wheel turns what is under the pointer, front app or not: only the
    /// pointer is needed, for as long as the finger keeps going.
    private func scroll(_ p: CGPoint, _ dx: Double, _ dy: Double) {
        if scrolling == nil {
            guard borrow(p, click: false) else { return }
            post(.mouseMoved, p)
        }
        if let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32((-dy).rounded()), wheel2: Int32((-dx).rounded()), wheel3: 0) {
            e.location = p
            e.post(tap: .cghidEventTap)
            posted = ProcessInfo.processInfo.systemUptime
        }
        scrolling?.cancel()
        let done = DispatchWorkItem { self.scrolling = nil; if self.menu == nil { self.giveBack() } }
        scrolling = done
        queue.asyncAfter(deadline: .now() + 0.2, execute: done)
    }

    private func menuOpen() -> Bool {
        guard let app else { return false }
        return listed(onScreen: true).contains {
            $0[kCGWindowOwnerPID as String] as? pid_t == app.pid && ($0[kCGWindowLayer as String] as? Int ?? 0) >= 101
        }
    }

    /// With nobody at the Mac the app on the phone stays in front, as it
    /// works best; when the phone is done, all is as it was either way.
    private func giveBack(all: Bool = false) {
        guard let was = borrowed, all || present, !dragging || all else { return }
        if dragging { post(.leftMouseUp, CGEvent(source: nil)?.location ?? .zero); dragging = false }
        borrowed = nil
        CGWarpMouseCursorPosition(was.pointer)
        posted = ProcessInfo.processInfo.systemUptime
        guard was.front != 0 else { return }
        let e = AXUIElementCreateApplication(was.front)
        for _ in 0..<5 {
            // Its own word: an app in front with no window left has no focus for `front` to find.
            if value(e, "AXFrontmost") as Bool? == true { return }
            set(e, "AXFrontmost", true)
            usleep(80_000)
        }
        log("front app \(was.front) did not come back; it is \(front())")
    }
}
