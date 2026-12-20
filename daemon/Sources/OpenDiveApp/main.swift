// OpenDive menu-bar app: hold Command+Shift+Space, say what you want, let go.
// Speech becomes text on this Mac (Apple's recognizer, on device when the Mac
// supports it), the text goes to a warm `odrun.py --serve` process, and odax
// presses the controls in the app that was in front. A pill at the top of the
// screen shows what was heard, each command as it runs, and the time from
// letting go of the keys to done. Escape twice stops the current request.
import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreAudio
import Speech

let browsers: Set<String> = ["com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser",
                             "org.mozilla.firefox", "com.brave.Browser", "com.microsoft.edgemac"]

// MARK: Log: every step, so a request that does nothing can be traced

let logURL: URL = {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/OpenDive")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("opendive.log")
}()

private let logQueue = DispatchQueue(label: "opendive.log")

/// Appends one line to the log, off the calling thread.
func log(_ line: String) {
    let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current,
                                            formatOptions: [.withFullTime, .withFractionalSeconds])
    logQueue.async {
        guard let data = "\(stamp) \(line)\n".data(using: .utf8) else { return }
        let fd = open(logURL.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard fd >= 0 else { return }
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }
        close(fd)
    }
}

// MARK: Highlight: a ring flashed over each element OpenDive presses

final class Highlight {
    private var panels: [NSPanel] = []

    /// `frame` is in Accessibility coordinates: top-left origin of the primary screen.
    func flash(_ frame: CGRect) {
        let primary = NSScreen.screens.first?.frame.height ?? 0
        let rect = NSRect(x: frame.minX - 4, y: primary - frame.maxY - 4, width: frame.width + 8, height: frame.height + 8)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        let ring = NSView()
        ring.wantsLayer = true
        ring.layer?.borderColor = NSColor.systemOrange.cgColor
        ring.layer?.borderWidth = 3
        ring.layer?.cornerRadius = 8
        ring.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.15).cgColor
        panel.contentView = ring
        panel.orderFrontRegardless()
        panels.append(panel)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; panel.animator().alphaValue = 0 }) {
                panel.orderOut(nil)
                self?.panels.removeAll { $0 === panel }
            }
        }
    }
}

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

// MARK: Microphone choice

/// The mic of the device you are listening through (EarPods, AirPods, a headset) when it
/// has one, else the system default input. Listening on the laptop mic while you speak
/// into a headset gives the recognizer near silence.
enum Microphone {
    static func pick() -> (id: AudioDeviceID, name: String)? {
        if let out = device(kAudioHardwarePropertyDefaultOutputDevice) {
            // One device for both (AirPods), or a sibling input of the same hardware: USB
            // EarPods are "EarPods" out and "EarPods Microphone" in, with UIDs differing
            // only in the last field.
            let outName = name(out), outBase = uid(out).map(base).flatMap { $0.isEmpty ? nil : $0 }
            let match = allDevices().first { id in
                inputChannels(id) > 0
                    && (id == out || (outBase != nil && uid(id).map(base) == outBase) || name(id).hasPrefix(outName))
            }
            if let match { return (match, name(match)) }
        }
        return device(kAudioHardwarePropertyDefaultInputDevice).map { ($0, name($0)) }
    }

    private static func base(_ uid: String) -> String {
        uid.split(separator: ":").dropLast().joined(separator: ":")
    }

    private static func allDevices() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func uid(_ id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func device(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let ok = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr
        return ok && id != 0 ? id : nil
    }

    private static func inputChannels(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                              mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func name(_ id: AudioDeviceID) -> String {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return "device \(id)" }
        return value.takeRetainedValue() as String
    }
}

// MARK: Speech to text

func failure(_ message: String) -> NSError {
    NSError(domain: "OpenDive", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

/// Loudest sample of a recording, written on the audio thread and read after it stops.
final class Level {
    private let lock = NSLock()
    private var peak: Float = 0
    private var buffers = 0

    func reset() { lock.lock(); peak = 0; buffers = 0; lock.unlock() }

    func add(_ buf: AVAudioPCMBuffer) {
        var p: Float = 0
        if let ch = buf.floatChannelData?[0] { for i in 0..<Int(buf.frameLength) { p = max(p, abs(ch[i])) } }
        lock.lock(); peak = max(peak, p); buffers += 1; lock.unlock()
    }

    var summary: String { lock.lock(); defer { lock.unlock() }; return String(format: "%d buffers, peak %.3f", buffers, peak) }
}

/// The request the audio tap feeds; swapped on main while the tap runs on the audio thread.
final class RequestBox {
    private let lock = NSLock()
    private var req: SFSpeechAudioBufferRecognitionRequest?
    func set(_ r: SFSpeechAudioBufferRecognitionRequest?) { lock.lock(); req = r; lock.unlock() }
    func append(_ buf: AVAudioPCMBuffer) { lock.lock(); let r = req; lock.unlock(); r?.append(buf) }
}

final class Listener {
    private let level = Level()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let engine = AVAudioEngine()
    private let box = RequestBox()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var tapped = false
    /// Bumped on every new recognition; callbacks and timers from an older one are ignored.
    private var session = 0
    private var text = ""
    private var finished: ((String) -> Void)?
    /// Always-on mode: each pause after speech delivers the utterance here.
    private var onUtterance: ((String) -> Void)?
    private var pause: DispatchWorkItem?
    var onPartial: (String) -> Void = { _ in }
    var onDevice: Bool { recognizer?.supportsOnDeviceRecognition ?? false }
    var continuous: Bool { onUtterance != nil }

    /// Push to talk: records until `stop`.
    func start() throws {
        try openMic()
        recognize()
    }

    /// Always on: records until `stopContinuous`, handing over each utterance once the
    /// speaker pauses for `gap` seconds.
    func startContinuous(gap: Double = 0.8, _ utterance: @escaping (String) -> Void) throws {
        try openMic()
        quickFailures = 0
        onUtterance = utterance
        pauseGap = gap
        recognize()
    }
    private var pauseGap = 0.8

    func stopContinuous() {
        onUtterance = nil
        pause?.cancel()
        teardown()
    }

    private func openMic() throws {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw failure("Allow OpenDive under System Settings → Privacy & Security → Speech Recognition")
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw failure("Allow OpenDive under System Settings → Privacy & Security → Microphone")
        }
        guard let recognizer, recognizer.isAvailable else { throw failure("Speech recognition is not available") }
        var micName = "system default"
        if let mic = Microphone.pick(), let unit = engine.inputNode.audioUnit {
            var id = mic.id
            if AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                    &id, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr { micName = mic.name }
        }
        // After switching device the node's output format still describes the old mic;
        // the input format is the new device's, and a tap in the wrong one gets no buffers.
        let format = engine.inputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0 else { throw failure("No microphone found") }
        log("listening on \(micName): \(format.sampleRate) Hz, \(format.channelCount) ch, on device \(recognizer.supportsOnDeviceRecognition)")
        let box = box, level = level
        level.reset()
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buf, _ in
            box.append(buf)
            level.add(buf)
        }
        tapped = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            teardown()
            throw error
        }
    }

    /// Starts a recognition on the open mic.
    private func recognize() {
        guard let recognizer else { return }
        session += 1
        let mine = session
        text = ""
        finished = nil
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request = req
        box.set(req)
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.session == mine else { return }
                if let result {
                    // After a pause the recognizer can finish with an empty transcript;
                    // keep what it already heard.
                    let heard = result.bestTranscription.formattedString
                    if !heard.isEmpty { self.text = heard }
                    if self.finished == nil, !heard.isEmpty {
                        self.onPartial(self.text)
                        if self.continuous { self.armPause(mine) }
                    }
                }
                let ended = result?.isFinal == true || error != nil
                if let error, (error as NSError).code != 1110 {
                    log("speech error: \(error.localizedDescription) (\((error as NSError).domain) \((error as NSError).code))")
                }
                if ended {
                    if self.continuous {
                        let quick = error != nil && (error as NSError?)?.code != 1110
                        self.handOver(mine, failed: quick)
                    } else {
                        self.finish(mine)
                    }
                }
            }
        }
    }

    private func armPause(_ which: Int) {
        pause?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.handOver(which) }
        pause = work
        DispatchQueue.main.asyncAfter(deadline: .now() + pauseGap, execute: work)
    }

    /// Always-on: deliver what was said since the last pause and listen for the next one.
    /// Also restarts recognition when Apple ends a task (about a minute per task).
    private func handOver(_ which: Int, failed: Bool = false) {
        guard which == session, let deliver = onUtterance else { return }
        pause?.cancel()
        let said = text
        let oldTask = task, oldRequest = request
        // A recognizer that errors at once (Siri or Dictation off, network gone) must not spin.
        quickFailures = failed && said.isEmpty ? quickFailures + 1 : 0
        if quickFailures >= 3 {
            oldTask?.cancel()
            onGiveUp("Speech recognition keeps failing; listening stopped")
            return
        }
        let restart = { [weak self] in
            guard let self, self.onUtterance != nil else { return }
            self.recognize()  // swaps the tap's request first, so no audio reaches the ended one
            oldTask?.cancel()
            oldRequest?.endAudio()
        }
        if quickFailures > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: restart) } else { restart() }
        if !said.isEmpty { deliver(said) }
    }
    private var quickFailures = 0
    var onGiveUp: (String) -> Void = { _ in }

    /// Stops the microphone and calls `done` with the final transcript, or with the
    /// latest partial one if the recognizer has not finished within `wait` seconds.
    func stop(wait: Double = 1.2, done: @escaping (String) -> Void) {
        let mine = session
        engine.stop()
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
        request?.endAudio()
        log("audio: \(level.summary)")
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
        box.set(nil)
        task?.cancel()
        task = nil
        request = nil
        session += 1
    }
}

// MARK: Runner: one warm `odrun.py --serve` process

final class Runner {
    var onAction: (_ cmd: String, _ result: String) -> Void = { _, _ in }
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
        // Opened from Finder or `open`, the app has launchd's PATH, which misses Homebrew and
        // ~/.local/bin, where python3 and the optional `sessions`/`agents` CLIs usually live.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]
            .joined(separator: ":")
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
                self.onAction(ns.substring(with: m.range(at: 1)), ns.substring(with: m.range(at: 2)))
            } else if !line.hasPrefix("[secrets]") {
                log("odrun: \(line)")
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

    /// Starts odrun ahead of the first request, so that request pays no Python start or TLS setup.
    func warm() {
        if proc == nil { try? launch() }
    }

    func send(app: NSRunningApplication, goal: String, context: String = "") throws {
        if proc == nil { errTail = ""; try launch() }
        let req: [String: Any] = ["app": app.localizedName ?? "", "pid": Int(app.processIdentifier), "goal": goal,
                                  "web": browsers.contains(app.bundleIdentifier ?? ""), "fleet": true,
                                  "context": context]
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
    let highlight = Highlight()

    /// The element frame from an odax result such as `press ok AXPress 25 AXButton "3" @1146,563,48,48`.
    static func frame(in result: String) -> CGRect? {
        guard let at = result.range(of: "@", options: .backwards) else { return nil }
        let n = result[at.upperBound...].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        return n.count == 4 ? CGRect(x: n[0], y: n[1], width: n[2], height: n[3]) : nil
    }
    var status: NSStatusItem!
    var target: NSRunningApplication?
    var lastOther: NSRunningApplication?
    var lines: [String] = []
    var released = Date()
    var listening = false
    var pressedAt = Date.distantPast
    /// The previous request and reply, sent along with the next request for a minute.
    var lastExchange: (goal: String, reply: String, at: Date)?
    var lastGoal = ""
    var lastEscape = Date.distantPast
    var typeWindow: NSPanel?

    func applicationDidFinishLaunching(_ note: Notification) {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "OpenDive")
        let menu = NSMenu()
        menu.addItem(withTitle: "Hold ⇧⌘Space to talk, or tap it to listen all the time", action: nil, keyEquivalent: "")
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
            guard let self, e.keyCode == UInt16(kVK_Escape), self.runner.busy || self.listener.continuous else { return }
            if Date().timeIntervalSince(self.lastEscape) < 0.6 {
                if self.runner.busy { self.runner.stop(); self.say("Stopped", linger: 2) }
                else { self.stopAlways() }
                self.lastEscape = .distantPast
            } else {
                self.lastEscape = Date()
            }
        }

        listener.onGiveUp = { [weak self] why in
            log(why)
            self?.stopAlways()
            self?.say(why, linger: 6)
        }
        listener.onPartial = { [weak self] text in
            guard let self, !self.runner.busy else { return }
            if self.listener.continuous && (self.lines.last.map { !$0.hasPrefix("Listening") } ?? true) { self.lines = [] }
            self.say("Listening: \(text)", linger: self.listener.continuous ? 3 : nil)
        }
        runner.onAction = { [weak self] cmd, result in
            log("action: \(cmd) -> \(result)")
            if cmd.hasPrefix("say \""), cmd.hasSuffix("\"") {
                self?.say(String(cmd.dropFirst(5).dropLast()))
                return
            }
            let ok = result.contains(" ok ") || result.hasPrefix("ok")
            self?.say("· \(cmd)" + (ok ? "" : "  (\(result))"))
            if let frame = Self.frame(in: result) { self?.highlight.flash(frame) }
        }
        runner.onResult = { [weak self] r in
            log("result: \(r["status"] ?? "?") total \(r["total_s"] ?? "?")s actions \(r["actions"] ?? "?")")
            self?.finished(r)
        }
        runner.onExit = { [weak self] why in
            log("odrun exited: \(why)")
            self?.say("Stopped: \(why)", linger: 6)
        }
        // Hold to talk. A tap turns always-on listening on or off.
        HotKey.onDown = { [weak self] in
            guard let self else { return }
            log("hotkey down")
            if self.listener.continuous { self.stopAlways(); return }
            self.pressedAt = Date()
            self.startListening()
        }
        HotKey.onUp = { [weak self] in
            guard let self, self.listening else { return }
            let held = Date().timeIntervalSince(self.pressedAt)
            log(String(format: "hotkey up after %.2fs", held))
            if held >= 0.5 {
                self.stopListening()
            } else {
                self.listening = false
                self.listener.stopContinuous()
                self.startAlways()
            }
        }
        let registered = HotKey.register()
        log("launched; hotkey Command+Shift+Space \(registered ? "registered" : "taken by another app"); "
            + "accessibility \(AXIsProcessTrusted()); key \(ProcessInfo.processInfo.environment["CEREBRAS_API_KEY"] == nil ? "missing" : "present")")
        if ProcessInfo.processInfo.environment["CEREBRAS_API_KEY"] != nil { runner.warm() }
        if !registered { say("Command+Shift+Space is taken by another app; use Type a request…", linger: 8) }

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
            log("recording")
            say("Listening\(listener.onDevice ? "" : " (Apple server recognition)")…")
        } catch {
            log("listen failed: \(error.localizedDescription)")
            say(error.localizedDescription, linger: 6)
        }
    }

    func startAlways() {
        do {
            try listener.startContinuous { [weak self] text in self?.heardAlways(text) }
            status.button?.image = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "OpenDive listening")
            lines = []
            say("Always listening. Tap ⇧⌘Space or press Escape twice to stop", linger: 3)
            log("always listening on")
        } catch {
            log("listen failed: \(error.localizedDescription)")
            say(error.localizedDescription, linger: 6)
        }
    }

    func stopAlways() {
        listener.stopContinuous()
        status.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "OpenDive")
        lines = []
        say("Stopped listening", linger: 2)
        log("always listening off")
    }

    /// One utterance in always-on mode, acted on in whatever app is in front now.
    func heardAlways(_ text: String) {
        let words = text.split(separator: " ").count
        let answering = lastExchange.map { $0.reply.hasSuffix("?") && Date().timeIntervalSince($0.at) < 60 } ?? false
        guard words >= 2 || answering else { log("ignored short speech: \"\(text)\""); return }
        guard !runner.busy else { log("ignored while busy: \"\(text)\""); return }
        target = NSWorkspace.shared.frontmostApplication
        released = Date()
        submit(text)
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
        log("heard: \"\(goal)\" for \(target?.localizedName ?? "?")")
        guard !goal.isEmpty else { say("Didn't catch that", linger: 2); return }
        guard let target, target.processIdentifier != getpid() else { say("No app in front to act on", linger: 3); return }
        lines = ["\(target.localizedName ?? "App"): “\(goal)”"]
        lastGoal = goal
        var context = ""
        if let last = lastExchange, Date().timeIntervalSince(last.at) < 60 {
            context = "Just before, the user said \"\(last.goal)\" and you replied \"\(last.reply)\"."
        }
        do { try runner.send(app: target, goal: goal, context: context) } catch { say("Could not run: \(error.localizedDescription)", linger: 6) }
    }

    func finished(_ r: [String: Any]) {
        let reply = ((r["said"] as? [String]) ?? []).joined(separator: " ")
        lastExchange = (r["status"] as? String) == "done"
            ? (goal: lastGoal, reply: reply.isEmpty ? "(it did that)" : reply, at: Date()) : nil
        let status = r["status"] as? String ?? "?"
        let since = Date().timeIntervalSince(released)
        if status == "done" {
            let said = !((r["said"] as? [String]) ?? []).isEmpty
            say(String(format: "%.1fs", since), linger: said ? 8 : 4)
        } else {
            let why: String
            switch status {
            case "max_turns": why = "Gave up after 4 tries"
            case "fail the model wrote no command", "empty reply": why = "I can't do that from this screen yet"
            default: why = "Stopped: \(status)"
            }
            say(why, linger: 6)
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
