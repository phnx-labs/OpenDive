// OpenDive menu-bar app: hold Command+Shift+Space, say what you want, let go.
// Speech becomes text on this Mac (Apple's recognizer, on device when the Mac
// supports it), the text goes to a warm `odrun.py --serve` process, and odax
// presses the controls in the app that was in front. A pill at the top of the
// screen shows what was heard, each command as it runs, and the time from
// letting go of the keys to done. Escape twice stops the current request.
import AppKit
import AVFoundation
import Carbon.HIToolbox
import Speech

let browsers: Set<String> = ["com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser",
                             "org.mozilla.firefox", "com.brave.Browser", "com.microsoft.edgemac"]

// MARK: Pill

final class Pill {
    private let panel: NSPanel
    private let label = NSTextField(wrappingLabelWithString: "")
    private var hideWork: DispatchWorkItem?

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 60),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        let bg = NSVisualEffectView()
        bg.material = .hudWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 14
        label.font = .systemFont(ofSize: 13)
        label.textColor = .labelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -16),
            label.topAnchor.constraint(equalTo: bg.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: bg.bottomAnchor, constant: -10),
        ])
        panel.contentView = bg
    }

    /// Shows `lines`, newest last. `linger` hides the pill that many seconds later.
    func show(_ lines: [String], linger: Double? = nil) {
        hideWork?.cancel()
        label.stringValue = lines.suffix(6).joined(separator: "\n")
        let size = label.sizeThatFits(NSSize(width: 488, height: 400))
        let screen = NSScreen.main?.visibleFrame ?? .zero
        let frame = NSRect(x: screen.midX - 260, y: screen.maxY - size.height - 32, width: 520, height: size.height + 20)
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        if let linger {
            let work = DispatchWorkItem { [weak self] in self?.panel.orderOut(nil) }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + linger, execute: work)
        }
    }
}

// MARK: Hold-to-talk hotkey (Carbon hot keys need no input-monitoring permission)

final class HotKey {
    static var onDown: () -> Void = {}
    static var onUp: () -> Void = {}

    /// False when another app already holds the shortcut (Skydive's launcher can be
    /// Control+Option+Space or Option+Shift+Space, so OpenDive uses Command+Shift+Space).
    static func register() -> Bool {
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            if GetEventKind(event) == UInt32(kEventHotKeyPressed) { HotKey.onDown() } else { HotKey.onUp() }
            return noErr
        }, 2, &types, nil, nil)
        var ref: EventHotKeyRef?
        return RegisterEventHotKey(UInt32(kVK_Space), UInt32(cmdKey | shiftKey),
                                   EventHotKeyID(signature: OSType(0x4F444956), id: 1), GetApplicationEventTarget(),
                                   0, &ref) == noErr
    }
}

// MARK: Speech to text

func failure(_ message: String) -> NSError {
    NSError(domain: "OpenDive", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

final class Listener {
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var tapped = false
    /// Bumped on every start; callbacks and timers from an older session are ignored.
    private var session = 0
    private var text = ""
    private var finished: ((String) -> Void)?
    var onPartial: (String) -> Void = { _ in }
    var onDevice: Bool { recognizer?.supportsOnDeviceRecognition ?? false }

    func start() throws {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw failure("Allow OpenDive under System Settings → Privacy & Security → Speech Recognition")
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw failure("Allow OpenDive under System Settings → Privacy & Security → Microphone")
        }
        guard let recognizer, recognizer.isAvailable else { throw failure("Speech recognition is not available") }
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { throw failure("No microphone found") }
        session += 1
        let mine = session
        text = ""
        finished = nil
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request = req
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.session == mine, self.request === req else { return }
                if let result {
                    self.text = result.bestTranscription.formattedString
                    if self.finished == nil { self.onPartial(self.text) }
                }
                if result?.isFinal == true || error != nil { self.finish(mine) }
            }
        }
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buf, _ in req.append(buf) }
        tapped = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            teardown()
            throw error
        }
    }

    /// Stops the microphone and calls `done` with the final transcript, or with the
    /// latest partial one if the recognizer has not finished within `wait` seconds.
    func stop(wait: Double = 1.2, done: @escaping (String) -> Void) {
        let mine = session
        engine.stop()
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
        request?.endAudio()
        finished = done
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.finish(mine) }
    }

    private func finish(_ which: Int) {
        guard which == session, let done = finished else { return }
        finished = nil
        teardown()
        done(text)
    }

    private func teardown() {
        engine.stop()
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
        task?.cancel()
        task = nil
        request = nil
    }
}

// MARK: Runner: one warm `odrun.py --serve` process

final class Runner {
    var onAction: (String) -> Void = { _ in }
    var onResult: ([String: Any]) -> Void = { _ in }
    var onExit: (String) -> Void = { _ in }
    private var proc: Process?
    private var stdin: FileHandle?
    private var errTail = ""
    private let action = try! NSRegularExpression(pattern: #"^\s*[\d.]+s (.+?) -> (.*)$"#)

    var busy = false

    private func launch() throws {
        let res = Bundle.main.resourceURL!
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", res.appendingPathComponent("odrun.py").path, "--serve"]
        var env = ProcessInfo.processInfo.environment
        env["ODAX_BIN"] = res.appendingPathComponent("odax").path
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        // Lines from a process that was stopped or replaced are dropped.
        outPipe.fileHandleForReading.readabilityHandler = lines { [weak self, weak p] line in
            guard let self, let p, self.proc === p, let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            self.busy = false
            self.onResult(obj)
        }
        errPipe.fileHandleForReading.readabilityHandler = lines { [weak self, weak p] line in
            guard let self, let p, self.proc === p else { return }
            let ns = line as NSString
            if let m = self.action.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                let res = ns.substring(with: m.range(at: 2))
                self.onAction(ns.substring(with: m.range(at: 1)) + (res.hasPrefix("press ok") || res.hasPrefix("ok") ? "" : "  (\(res))"))
            } else if !line.hasPrefix("[secrets]") {
                self.errTail = line
            }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self, self.proc === proc else { return }
                self.proc = nil
                self.stdin = nil
                if self.busy { self.busy = false; self.onExit(self.errTail.isEmpty ? "odrun exited" : self.errTail) }
            }
        }
        try p.run()
        proc = p
        stdin = inPipe.fileHandleForWriting
    }

    func send(app: NSRunningApplication, goal: String) throws {
        if proc == nil { errTail = ""; try launch() }
        let req: [String: Any] = ["app": app.localizedName ?? "", "pid": Int(app.processIdentifier), "goal": goal,
                                  "web": browsers.contains(app.bundleIdentifier ?? "")]
        var data = try JSONSerialization.data(withJSONObject: req)
        data.append(0x0A)
        busy = true
        do {
            try stdin?.write(contentsOf: data)
        } catch {
            stop()
            throw failure(errTail.isEmpty ? "odrun is not running" : errTail)
        }
    }

    /// SIGTERM: odrun closes its odax daemons and exits, cancelling the request
    /// mid-reply. The next request starts a new process.
    func stop() {
        busy = false
        proc?.terminate()
        proc = nil
        stdin = nil
    }

    /// Splits a pipe's output into lines and delivers each on the main queue.
    private func lines(_ each: @escaping (String) -> Void) -> (FileHandle) -> Void {
        var buffer = Data()
        return { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; return }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...nl)
                DispatchQueue.main.async { each(line) }
            }
        }
    }
}

// MARK: App

final class App: NSObject, NSApplicationDelegate {
    let pill = Pill()
    let listener = Listener()
    let runner = Runner()
    var status: NSStatusItem!
    var target: NSRunningApplication?
    var lastOther: NSRunningApplication?
    var lines: [String] = []
    var released = Date()
    var listening = false
    var lastEscape = Date.distantPast
    var typeWindow: NSPanel?

    func applicationDidFinishLaunching(_ note: Notification) {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "OpenDive")
        let menu = NSMenu()
        menu.addItem(withTitle: "Hold ⇧⌘Space and talk", action: nil, keyEquivalent: "")
        menu.addItem(withTitle: "Type a request…", action: #selector(typeRequest), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: keyStatus(), action: nil, keyEquivalent: "")
        menu.addItem(withTitle: "Quit OpenDive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        status.menu = menu

        lastOther = NSWorkspace.shared.frontmostApplication
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if let app, app.processIdentifier != getpid() { self?.lastOther = app }
        }
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.keyCode == UInt16(kVK_Escape), self.runner.busy else { return }
            if Date().timeIntervalSince(self.lastEscape) < 0.6 {
                self.runner.stop()
                self.say("Stopped", linger: 2)
                self.lastEscape = .distantPast
            } else {
                self.lastEscape = Date()
            }
        }

        listener.onPartial = { [weak self] text in self?.say("Listening: \(text)") }
        runner.onAction = { [weak self] cmd in
            if cmd.hasPrefix("say \""), cmd.hasSuffix("\"") {
                self?.say(String(cmd.dropFirst(5).dropLast()))
            } else {
                self?.say("· \(cmd)")
            }
        }
        runner.onResult = { [weak self] r in self?.finished(r) }
        runner.onExit = { [weak self] why in self?.say("Stopped: \(why)", linger: 6) }
        HotKey.onDown = { [weak self] in self?.startListening() }
        HotKey.onUp = { [weak self] in self?.stopListening() }
        if !HotKey.register() { say("Command+Shift+Space is taken by another app; use Type a request…", linger: 8) }

        SFSpeechRecognizer.requestAuthorization { _ in }
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        if !AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) {
            say("Allow OpenDive in System Settings → Privacy & Security → Accessibility", linger: 8)
        }
    }

    func keyStatus() -> String {
        ProcessInfo.processInfo.environment["CEREBRAS_API_KEY"] == nil
            ? "No CEREBRAS_API_KEY: see README" : "Model: Inkling 2 Small on Cerebras"
    }

    func say(_ line: String, linger: Double? = nil) {
        if line.hasPrefix("Listening: "), let last = lines.last, last.hasPrefix("Listening") {
            lines[lines.count - 1] = line
        } else {
            lines.append(line)
        }
        pill.show(lines, linger: linger)
    }

    func startListening() {
        guard !listening, !runner.busy else { return }
        target = NSWorkspace.shared.frontmostApplication
        lines = []
        do {
            try listener.start()
            listening = true
            say("Listening\(listener.onDevice ? "" : " (Apple server recognition)")…")
        } catch {
            say(error.localizedDescription, linger: 6)
        }
    }

    func stopListening() {
        guard listening else { return }
        listening = false
        released = Date()
        listener.stop { [weak self] text in self?.submit(text) }
    }

    func submit(_ text: String, spoken: Bool = true) {
        let goal = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !runner.busy else { say("Still working on the last request; Escape twice stops it", linger: 3); return }
        guard !goal.isEmpty else { say("Didn't catch that", linger: 2); return }
        guard let target, target.processIdentifier != getpid() else { say("No app in front to act on", linger: 3); return }
        lines = ["\(target.localizedName ?? "App"): “\(goal)”"]
        if spoken { say(String(format: "Heard in %.2fs after you let go", Date().timeIntervalSince(released))) }
        do { try runner.send(app: target, goal: goal) } catch { say("Could not run: \(error.localizedDescription)", linger: 6) }
    }

    func finished(_ r: [String: Any]) {
        let status = r["status"] as? String ?? "?"
        let since = Date().timeIntervalSince(released)
        if status == "done" {
            let said = !((r["said"] as? [String]) ?? []).isEmpty
            say(String(format: "Done in %.2fs (model and actions %.2fs)", since,
                       r["total_s"] as? Double ?? 0), linger: said ? 12 : 5)
        } else {
            say(status == "max_turns" ? "Gave up after 4 tries" : "Stopped: \(status)", linger: 6)
        }
    }

    @objc func typeRequest() {
        target = lastOther
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 44),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "OpenDive: \(target?.localizedName ?? "no app")"
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 400, height: 24))
        field.placeholderString = "What should it do?"
        field.target = self
        field.action = #selector(typed(_:))
        panel.contentView?.addSubview(field)
        panel.center()
        typeWindow = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    @objc func typed(_ field: NSTextField) {
        let text = field.stringValue
        typeWindow?.close()
        typeWindow = nil
        target?.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.released = Date()
            self?.submit(text, spoken: false)
        }
    }
}

signal(SIGPIPE, SIG_IGN)  // a write to odrun's dead stdin pipe must throw, not kill the app
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
