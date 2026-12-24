import AppKit
import ApplicationServices
import Foundation

// odax: warm Accessibility daemon for open-dive. Acts only when served with --act.
//
//   odax bench  <app> [--web] [--n 300] [--watch 10]   in-process timing report
//   odax serve  <app> [--web] [--act] [--window TITLE] [--sock /tmp/odax.sock]
//                                                       long-running daemon; --window confines
//                                                       render, find and actions to one window
//   odax q      '<command>' [--sock ...]                one command to a daemon
//   odax qbench '<command>' [--n 200] [--sock ...]      socket round-trip timing
//   odax pressbench <title> <other> [--n 40]            Finder only: AXPress back and
//                                                       forward, timed to the AX change
//
// Daemon commands, one per line:
//   find [role] "text"   cached lookup plus one live verify of the hit
//   diff [rev] [budget]  diff lines since a revision, capped by a line budget
//   render [budget]      pruned LM-readable tree
//   refresh              full re-walk
//   stats                node count, revision, notification and flush timings
//   get TARGET           live label of one element
// With --act, also:
//   press TARGET         AXPress, else AXOpen, else select, on the element or up to 3
//                        ancestors; no pointer movement or focus change
//   set TARGET "text"    set AXValue
//   type TARGET "text" [enter]
//                        focus the element and type real keystrokes to this app only
//                        (web inputs ignore AXValue); `enter` presses Return after.
//                        Keys go to the app's key window, so `--window` does not
//                        scope them, and `ok` means focus took, not that keys landed.
//   key SPEC             post one shortcut, e.g. `key cmd+t`, to this app only; it stays
//                        in the background (same caveats as `type`)
//   open "URL"           open URL with this app without activating it, e.g. a new
//                        browser tab
// TARGET is `#REF` or `ROLE "LABEL"` (exact label first, then substring, as find;
// `ROLE ""` is the first unlabeled element of that role).
//   settle MS            run the observer until no AX change for MS (max 1s), then flush
//   arm                  start a takeover watch: after it, any mouse input or key press from
//                        the hardware makes every action fail with `err stopped`, until the
//                        next `arm`. Replies with how long the hardware has been idle.
// `set`, `type` and `key` refuse password fields (AXSecureTextField), so a model never types a secret.
// Several commands may be sent at once, one per line; replies are concatenated.

setvbuf(stdout, nil, _IOLBF, 0)
var acting = false
var args = Array(CommandLine.arguments.dropFirst())

func flag(_ name: String) -> Bool {
    if let i = args.firstIndex(of: name) { args.remove(at: i); return true }
    return false
}

func option(_ name: String, _ def: String) -> String {
    if let i = args.firstIndex(of: name), i + 1 < args.count {
        let v = args[i + 1]; args.removeSubrange(i...i + 1); return v
    }
    return def
}

func die(_ msg: String) -> Never { FileHandle.standardError.write((msg + "\n").data(using: .utf8)!); exit(1) }

func resolveApp(_ q: String) -> NSRunningApplication? {
    let apps = NSWorkspace.shared.runningApplications
    if q == "front" { return NSWorkspace.shared.frontmostApplication }
    if let pid = Int32(q) { return apps.first { $0.processIdentifier == pid } }
    return apps.first { $0.bundleIdentifier == q } ?? apps.first { $0.localizedName?.lowercased() == q.lowercased() }
}

func attach(_ q: String, web: Bool) -> AXTree {
    guard AXIsProcessTrusted() else { die("odax: Accessibility permission is not granted to this process") }
    guard let app = resolveApp(q) else { die("odax: no running app matches \(q)") }
    let tree = AXTree(pid: app.processIdentifier, name: app.localizedName ?? q)
    if web {
        tree.enableWebAccessibility()
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
    }
    return tree
}

/// Splits `find button "Sign in"` into words, keeping quoted text together.
func tokenize(_ s: String) -> [String] {
    var out: [String] = [], cur = "", quoted = false
    for ch in s {
        if ch == "\"" { quoted.toggle(); if !quoted { out.append(cur); cur = "" }; continue }
        if ch == " " && !quoted { if !cur.isEmpty { out.append(cur); cur = "" }; continue }
        cur.append(ch)
    }
    if !cur.isEmpty { out.append(cur) }
    return out
}

/// Posts keystrokes to one process, so whatever app the user has in front is untouched.
/// Needs a window-server connection, and a short gap per event or web views drop keys.
func typeKeys(pid: pid_t, text: String, enter: Bool) {
    _ = NSApplication.shared
    let src = CGEventSource(stateID: .combinedSessionState)
    func post(_ e: CGEvent?) { e?.postToPid(pid); usleep(4_000) }
    usleep(50_000)
    for unit in text.utf16 {
        var c = unit
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down)
            e?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &c)
            post(e)
        }
    }
    if enter { for down in [true, false] { post(CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: down)) } }
}

/// US-layout virtual key codes for `key`.
let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
    "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
    "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
    "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
    ".": 47, "tab": 48, "space": 49, "`": 50, "delete": 51, "escape": 53, "esc": 53, "left": 123, "right": 124,
    "down": 125, "up": 126,
]
let modifierFlags: [String: CGEventFlags] = [
    "cmd": .maskCommand, "command": .maskCommand, "shift": .maskShift, "option": .maskAlternate,
    "opt": .maskAlternate, "alt": .maskAlternate, "ctrl": .maskControl, "control": .maskControl,
]

/// Posts one shortcut such as `cmd+t` to one process; the app stays where it is.
/// Returns nil when the spec has an unknown key or modifier.
func pressShortcut(pid: pid_t, spec: String) -> String? {
    let parts = spec.lowercased().split(separator: "+").map(String.init)
    guard let key = parts.last, let code = keyCodes[key] else { return nil }
    var flags = CGEventFlags()
    for m in parts.dropLast() {
        guard let f = modifierFlags[m] else { return nil }
        flags.insert(f)
    }
    _ = NSApplication.shared
    let src = CGEventSource(stateID: .combinedSessionState)
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
        e?.flags = flags
        e?.postToPid(pid)
        usleep(4_000)
    }
    return spec
}

/// Opens a URL with the app this daemon serves, without bringing it to the front. Any scheme the
/// app accepts; odrun only lets the model open http(s) URLs.
func openURL(pid: pid_t, _ raw: String) -> String? {
    guard let url = URL(string: raw), url.scheme != nil,
          let app = NSRunningApplication(processIdentifier: pid)?.bundleURL else { return nil }
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = false
    let done = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var failure: Error?
    NSWorkspace.shared.open([url], withApplicationAt: app, configuration: cfg) { _, err in
        lock.lock(); failure = err; lock.unlock()
        done.signal()
    }
    // The completion arrives on another queue; keep the run loop turning while we wait.
    let deadline = Date().addingTimeInterval(5)
    var completed = false
    while !completed && Date() < deadline {
        completed = done.wait(timeout: .now()) == .success
        if !completed { CFRunLoopRunInMode(.defaultMode, 0.01, true) }
    }
    lock.lock(); defer { lock.unlock() }
    return completed && failure == nil ? raw : nil
}

/// Milliseconds since the last mouse or keyboard input from the hardware. Keys odax posts to a
/// process do not count: they never pass through the HID system. Neither do modifier keys on
/// their own, so letting go of Command+Shift after the hold-to-talk shortcut is not a takeover.
func hardwareIdleMs() -> Double {
    let kinds: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                .mouseMoved, .leftMouseDragged, .rightMouseDragged, .scrollWheel]
    return kinds.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min()! * 1000
}

/// When the takeover watch started (`arm`); nil before the first one.
var armedAt: UInt64?

/// Whether the person used the mouse or keyboard since `arm`.
func takenOver() -> Bool {
    guard let armedAt else { return false }
    return hardwareIdleMs() < Double(nowNs() - armedAt) / 1e6
}

func secure(_ n: Node) -> Bool { n.role == "AXSecureTextField" || n.subrole == "AXSecureTextField" }

/// Whether the app's focused element is a password field, where a `key` would type a secret.
func focusIsSecure(_ tree: AXTree) -> Bool {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(tree.app, "AXFocusedUIElement" as CFString, &v) == .success,
          let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return false }
    return ["AXRole", "AXSubrole"].contains { name in
        var r: CFTypeRef?
        AXUIElementCopyAttributeValue(v as! AXUIElement, name as CFString, &r)
        return (r as? String) == "AXSecureTextField"
    }
}

func handle(_ tree: AXTree, _ text: String) -> String {
    text.split(separator: "\n").map { handleLine(tree, String($0)) }.joined()
}

/// Target of an action: `#REF`, or `ROLE "LABEL"` resolved through `find`.
/// Returns the node and the index of the first token after the target.
func target(_ tree: AXTree, _ tok: [String]) -> (Node, Int)? {
    guard tok.count >= 2 else { return nil }
    if tok[1].hasPrefix("#") {
        return Int(tok[1].dropFirst()).flatMap { tree.nodes[$0] }.flatMap { tree.inScope($0.id) ? ($0, 2) : nil }
    }
    guard tok.count >= 3, let h = tree.find(role: tok[1], text: tok[2]) else { return nil }
    return (h.node, 3)
}

func handleLine(_ tree: AXTree, _ line: String) -> String {
    let t0 = nowNs()
    let tok = tokenize(line.trimmingCharacters(in: .whitespacesAndNewlines))
    var body: [String]
    switch tok.first ?? "" {
    case "get":
        guard let (n, _) = target(tree, tok) else { return "err no such element\n" }
        tree.refreshAttrs(n.id)
        body = [n.line]
    case "arm":
        armedAt = nowNs()
        body = ["armed idle=\(fmtMs(hardwareIdleMs() * 1000))"]
    case "press", "set", "type", "settle":
        guard acting else { return "err actions are off, serve with --act\n" }
        if tok[0] != "settle" && takenOver() { return "err stopped: the owner used the mouse or keyboard\n" }
        if tok[0] == "settle" {
            let quiet = UInt64(max(0, min(Int(tok.count > 1 ? tok[1] : "") ?? 30, 1000))) * 1_000_000
            let start = nowNs()
            while nowNs() - max(start, tree.lastNotifyAt) < quiet && nowNs() - start < 1_000_000_000 {
                CFRunLoopRunInMode(.defaultMode, 0.001, true)
            }
            tree.flush()
            body = ["settled rev=\(tree.revision)"]
            break
        }
        guard let (n, rest) = target(tree, tok) else { return "err no such element\n" }
        if tok[0] != "press" && secure(n) { return "err OpenDive does not type into password fields\n" }
        var err: AXError, via = "AXValue", acted = n
        if tok[0] == "press" {
            (err, acted, via) = tree.activate(n)
        } else if tok[0] == "type" {
            via = "keys"
            err = AXUIElementSetAttributeValue(n.el, "AXFocused" as CFString, kCFBooleanTrue)
            if err == .success {
                typeKeys(pid: tree.pid, text: tok.count > rest ? tok[rest] : "", enter: tok.count > rest + 1 && tok[rest + 1] == "enter")
            }
        } else {
            err = AXUIElementSetAttributeValue(n.el, "AXValue" as CFString, (tok.count > rest ? tok[rest] : "") as CFString)
        }
        // Finder answers AXOpen with cannotComplete and then opens anyway.
        let sent = err == .success || (via == "AXOpen" && err == .cannotComplete)
        body = [sent ? "\(tok[0]) ok \(via) \(acted.line)" : "err \(tok[0]) \(n.id) \(via) AXError \(err.rawValue)"]
    case "key":
        guard acting else { return "err actions are off, serve with --act\n" }
        if takenOver() { return "err stopped: the owner used the mouse or keyboard\n" }
        if focusIsSecure(tree) { return "err OpenDive does not type into password fields\n" }
        guard tok.count == 2, let spec = pressShortcut(pid: tree.pid, spec: tok[1]) else {
            return "err usage: key [cmd+][shift+][option+][ctrl+]KEY, e.g. key cmd+t\n"
        }
        body = ["key ok \(spec)"]
    case "open":
        guard acting else { return "err actions are off, serve with --act\n" }
        if takenOver() { return "err stopped: the owner used the mouse or keyboard\n" }
        guard tok.count == 2, let url = openURL(pid: tree.pid, tok[1]) else {
            return "err usage: open \"URL\" (scheme required), and the app must accept it\n"
        }
        body = ["open ok \(url)"]
    case "find":
        guard tok.count >= 2 else { return "err usage: find [role] \"text\"\n" }
        let role = tok.count >= 3 ? tok[1] : nil
        if let h = tree.find(role: role, text: tok.last!) {
            body = ["hit \(h.node.line) rev=\(tree.revision) lookup=\(fmtMs(h.lookupUs)) verify=\(fmtMs(h.verifyUs))\(h.fresh ? "" : " stale-retried")"]
        } else {
            body = ["miss rev=\(tree.revision)"]
        }
    case "diff":
        let since = tok.count > 1 ? Int(tok[1]) ?? 0 : 0
        let budget = tok.count > 2 ? Int(tok[2]) : nil
        body = ["rev \(tree.revision)"] + tree.diff(since: since, budget: budget)
    case "render":
        body = tree.render(budget: tok.count > 1 ? Int(tok[1]) ?? 200 : 200)
    case "refresh":
        let us = tree.build()
        body = ["nodes \(tree.nodes.count) walk=\(fmtMs(us))"]
    case "stats":
        let lat = tree.flushes.map(\.latencyUs), work = tree.flushes.map(\.workUs)
        body = [
            "app \(tree.name) pid \(tree.pid) nodes \(tree.nodes.count) rev \(tree.revision)",
            "notifications \(tree.notifications) flushes \(tree.flushes.count)",
            "flush latency p50 \(fmtMs(percentile(lat, 0.5))) p95 \(fmtMs(percentile(lat, 0.95))) work p50 \(fmtMs(percentile(work, 0.5)))",
        ]
    case "ping":
        body = ["pong"]
    default:
        return "err unknown command\n"
    }
    let us = Double(nowNs() - t0) / 1000
    return (body + ["ok \(fmtMs(us))"]).joined(separator: "\n") + "\n"
}

// MARK: Unix socket server and client

func serve(_ tree: AXTree, sock path: String) {
    unlink(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { p in path.utf8CString.withUnsafeBytes { p.copyMemory(from: $0) } }
    let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard bound == 0, listen(fd, 16) == 0 else { die("odax: cannot listen on \(path)") }
    chmod(path, 0o600)
    let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    src.setEventHandler {
        let c = accept(fd, nil, nil)
        guard c >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = read(c, &buf, buf.count)
        if n > 0 {
            let reply = handle(tree, String(decoding: buf[0..<n], as: UTF8.self))
            _ = reply.utf8CString.withUnsafeBufferPointer { write(c, $0.baseAddress, $0.count - 1) }
        }
        close(c)
    }
    src.resume()
    print("odax serving \(tree.name) on \(path), \(tree.nodes.count) nodes")
    RunLoop.main.run()
}

func query(_ cmd: String, sock path: String) -> String? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(fd) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { p in path.utf8CString.withUnsafeBytes { p.copyMemory(from: $0) } }
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard ok == 0 else { return nil }
    _ = (cmd + "\n").utf8CString.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count - 1) }
    var out = [UInt8](), buf = [UInt8](repeating: 0, count: 65536)
    while true { let n = read(fd, &buf, buf.count); if n <= 0 { break }; out += buf[0..<n] }
    return String(decoding: out, as: UTF8.self)
}

// MARK: Bench

let interactive: Set<String> = [
    "AXButton", "AXLink", "AXMenuBarItem", "AXTextField", "AXCheckBox", "AXRadioButton",
    "AXPopUpButton", "AXMenuButton", "AXTab", "AXSearchField", "AXCell", "AXStaticText", "AXRow",
]

func bench(_ tree: AXTree, n: Int, watch: Double) {
    print("app \(tree.name) pid \(tree.pid)")
    var colds: [Double] = []
    for _ in 0..<3 { colds.append(tree.build()) }
    print("cold full walk: \(tree.nodes.count) nodes, runs \(colds.map { fmtMs($0) }.joined(separator: " "))")
    print("rendered pruned lines: \(tree.render(budget: 100_000).count)")
    print("observer registered: \(tree.observe())")

    // Targets: labeled, visible, interactive elements, unique by role and label.
    var seen = Set<String>()
    var targets: [(role: String, text: String, id: Int)] = []
    for node in tree.nodes.values.sorted(by: { $0.id < $1.id }) where interactive.contains(node.role) {
        let l = node.label
        guard !l.isEmpty, l.count <= 40, !l.hasSuffix("..."), node.frame.width * node.frame.height > 0 else { continue }
        let short = String(node.role.dropFirst(2)).lowercased()
        if seen.insert("\(short)|\(l.lowercased())").inserted { targets.append((short, l, node.id)) }
        if targets.count >= 40 { break }
    }
    guard !targets.isEmpty else { print("no labeled interactive targets in tree"); return }
    print("targets: \(targets.count), e.g. \(targets.prefix(5).map { "\($0.role) \"\($0.text)\"" }.joined(separator: ", "))")

    var lookups: [Double] = [], verifies: [Double] = [], totals: [Double] = []
    var hits = 0, exact = 0, stale = 0
    for i in 0..<n {
        let t = targets[i % targets.count]
        let t0 = nowNs()
        let h = tree.find(role: t.role, text: t.text)
        totals.append(Double(nowNs() - t0) / 1000)
        guard let h else { continue }
        hits += 1
        if h.node.id == t.id || h.node.label == t.text { exact += 1 }
        if !h.fresh { stale += 1 }
        lookups.append(h.lookupUs); verifies.append(h.verifyUs)
    }
    func line(_ name: String, _ xs: [Double]) -> String {
        "\(name): p50 \(fmtMs(percentile(xs, 0.5))) p95 \(fmtMs(percentile(xs, 0.95))) p99 \(fmtMs(percentile(xs, 0.99))) max \(fmtMs(xs.max() ?? .nan))"
    }
    print("targeted find x\(n): hits \(hits), label-exact \(exact), stale-retried \(stale)")
    print("  " + line("cache lookup", lookups))
    print("  " + line("live verify ", verifies))
    print("  " + line("find total  ", totals))

    // Incremental refresh of the largest window with no expected change: cost of a diff pass.
    let root = tree.nodes[tree.rootId]!
    let windows = root.children.compactMap { tree.nodes[$0] }.filter { $0.role == "AXWindow" }
    if let w = windows.max(by: { a, b in
        var x = Set<Int>(), y = Set<Int>()
        func ids(_ id: Int, _ s: inout Set<Int>) { guard s.insert(id).inserted, let n = tree.nodes[id] else { return }; n.children.forEach { ids($0, &s) } }
        ids(a.id, &x); ids(b.id, &y); return x.count < y.count
    }) {
        var times: [Double] = [], lines: [Int] = []
        for _ in 0..<10 {
            let t0 = nowNs()
            lines.append(tree.refresh(w.id).count)
            times.append(Double(nowNs() - t0) / 1000)
        }
        print("window subtree refresh \"\(w.label)\" \(tree.lastWalkVisited) nodes: " + line("", times) + ", diff lines \(lines)")
        // A small container: the parent of a target, the usual scope of a change notification.
        if let p = tree.nodes[targets[0].id]?.parent {
            var small: [Double] = []
            for _ in 0..<20 { let t0 = nowNs(); tree.refresh(p); small.append(Double(nowNs() - t0) / 1000) }
            print("small subtree refresh \(tree.lastWalkVisited) nodes: " + line("", small))
        }
    }

    if watch > 0 {
        let rev0 = tree.revision
        print("watching notifications for \(watch)s (passive, no input sent)")
        RunLoop.main.run(until: Date().addingTimeInterval(watch))
        tree.flush()
        let lat = tree.flushes.map(\.latencyUs), work = tree.flushes.map(\.workUs)
        print("notifications \(tree.notifications), flushes \(tree.flushes.count), revisions \(tree.revision - rev0)")
        if !lat.isEmpty {
            print("  " + line("notify-to-diff", lat))
            print("  " + line("flush work    ", work))
        }
        let d = tree.diff(since: rev0, budget: 12)
        if !d.isEmpty { print("sample diff (budget 12):"); d.forEach { print("  " + $0) } }
    }
}


// MARK: Press bench, Finder only

/// Alternates the toolbar back and forward buttons in one Finder window and times
/// each step: scoped find, AXPress call, first AX notification, and the window
/// title change arriving through the observer (verification without a screenshot).
func pressbench(_ tree: AXTree, window a: String, other b: String, n: Int) {
    tree.build()
    _ = tree.observe()
    func window() -> Node? {
        tree.nodes[tree.rootId]?.children.compactMap { tree.nodes[$0] }.first { $0.role == "AXWindow" && ($0.title == a || $0.title == b) }
    }
    guard let win = window() else { die("odax: no Finder window titled \(a) or \(b)") }
    print("window \(win.id) \"\(win.title)\", \(tree.nodes.count) nodes cached")
    var finds: [Double] = [], presses: [Double] = [], notifies: [Double] = [], verifies: [Double] = [], totals: [Double] = []
    var timeouts = 0, liveOnly = 0, done = 0
    let start = nowNs()
    for _ in 0..<n {
        let goingBack = win.title == b
        let label = goingBack ? "back" : "forward", expect = goingBack ? a : b
        let tf = nowNs()
        guard let hit = tree.find(role: "button", text: label, within: win.id) else { print("no \(label) button in window"); break }
        let tp = nowNs()
        let err = tree.press(hit.node)
        let tr = nowNs()
        guard err == .success else { print("AXPress \(label) failed: \(err.rawValue)"); break }
        var firstNotify: UInt64 = 0
        var verified = false
        while nowNs() < tp + 1_000_000_000 {
            CFRunLoopRunInMode(.defaultMode, 0.001, true)
            if firstNotify == 0 && tree.lastNotifyAt > tp { firstNotify = tree.lastNotifyAt }
            if win.title == expect { verified = true; break }
        }
        let tv = nowNs()
        if !verified {
            timeouts += 1
            var t: CFTypeRef?
            AXUIElementCopyAttributeValue(win.el, "AXTitle" as CFString, &t)
            if (t as? String) == expect { liveOnly += 1; tree.refresh(win.id) }
            print("no verified change after \(label), live title \((t as? String) ?? "?")")
            continue
        }
        done += 1
        finds.append(Double(tp - tf) / 1000)
        presses.append(Double(tr - tp) / 1000)
        if firstNotify > 0 { notifies.append(Double(firstNotify - tp) / 1000) }
        verifies.append(Double(tv - tp) / 1000)
        totals.append(Double(tv - tf) / 1000)
    }
    let el = Double(nowNs() - start) / 1e9
    func line(_ name: String, _ xs: [Double]) -> String {
        "\(name): p50 \(fmtMs(percentile(xs, 0.5))) p95 \(fmtMs(percentile(xs, 0.95))) max \(fmtMs(xs.max() ?? .nan))"
    }
    print("presses \(n), verified \(done), timeouts \(timeouts) (\(liveOnly) changed but not seen through the observer)")
    print("  " + line("scoped find        ", finds))
    print("  " + line("AXPress call       ", presses))
    print("  " + line("press to first note", notifies))
    print("  " + line("press to verified  ", verifies))
    print("  " + line("find+press+verify  ", totals))
    print(String(format: "sustained: %d verified actions in %.2fs, %.0f per minute", done, el, Double(done) * 60 / el))
    print("final title \"\(win.title)\"")
}

// MARK: Entry

let cmd = args.isEmpty ? "" : args.removeFirst()
let sock = option("--sock", "/tmp/odax.sock")
switch cmd {
case "bench":
    let web = flag("--web")
    let n = Int(option("--n", "300")) ?? 300
    let watch = Double(option("--watch", "0")) ?? 0
    guard let target = args.first else { die("usage: odax bench <app> [--web] [--n 300] [--watch 10]") }
    bench(attach(target, web: web), n: n, watch: watch)
case "serve":
    let web = flag("--web")
    acting = flag("--act")
    let window = option("--window", "")
    guard let target = args.first else { die("usage: odax serve <app> [--web] [--act] [--window TITLE] [--sock path]") }
    let tree = attach(target, web: web)
    tree.build()
    if !window.isEmpty {
        let matches = tree.nodes.values.filter { $0.role == "AXWindow" && $0.title == window }
        guard matches.count == 1, let w = matches.first else {
            die("odax: \(matches.count) \(tree.name) windows titled \(window), need exactly one")
        }
        tree.scopeEl = w.el
    }
    _ = tree.observe()
    serve(tree, sock: sock)
case "pressbench":
    // Approved for Finder only. Any other app is refused.
    let n = Int(option("--n", "40")) ?? 40
    guard args.count >= 2 else { die("usage: odax pressbench <window title> <other title> [--n 40], Finder only") }
    let tree = attach("com.apple.finder", web: false)
    pressbench(tree, window: args[0], other: args[1], n: n)
case "q":
    guard let c = args.first else { die("usage: odax q '<command>'") }
    guard let r = query(c, sock: sock) else { die("odax: no daemon on \(sock)") }
    print(r, terminator: "")
case "qbench":
    let n = Int(option("--n", "200")) ?? 200
    guard let c = args.first else { die("usage: odax qbench '<command>' [--n 200]") }
    var rt: [Double] = []
    var last = ""
    for _ in 0..<n {
        let t0 = nowNs()
        guard let r = query(c, sock: sock) else { die("odax: no daemon on \(sock)") }
        rt.append(Double(nowNs() - t0) / 1000)
        last = r
    }
    print(last, terminator: "")
    print("socket round trip x\(n): p50 \(fmtMs(percentile(rt, 0.5))) p95 \(fmtMs(percentile(rt, 0.95))) p99 \(fmtMs(percentile(rt, 0.99))) max \(fmtMs(rt.max() ?? .nan))")
default:
    die("usage: odax bench|serve|q|qbench, see header of Sources/odax/main.swift")
}
