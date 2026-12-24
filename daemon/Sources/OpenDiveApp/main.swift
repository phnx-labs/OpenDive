// OpenDive menu-bar app: hold Command+Shift+Space, say what you want, let go.
// Speech becomes text on this Mac (Apple's recognizer, on device when the Mac
// supports it), the text goes to a warm `odrun.py --serve` process, and odax
// presses the controls in the app that was in front. An orb at the top right
// shows what was heard, each command as it runs, and the time from letting go
// of the keys to done; its button or Escape twice stops the request, and a click
// opens a field to type one.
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

// MARK: Overlay: an orb with what it is doing and a stop button; click it to type

/// Takes typing without making OpenDive the active app, so the app in front stays in front.
final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    /// An accessory app has no Edit menu, so the field's Command shortcuts are routed here.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              let key = event.charactersIgnoringModifiers else { return super.performKeyEquivalent(with: event) }
        let actions: [String: Selector] = ["x": #selector(NSText.cut(_:)), "c": #selector(NSText.copy(_:)),
                                           "v": #selector(NSText.paste(_:)), "a": #selector(NSText.selectAll(_:)),
                                           "z": Selector(("undo:"))]
        if let action = actions[key], NSApp.sendAction(action, to: nil, from: self) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// Clicks anywhere but a button or the text field open the overlay.
final class ClickView: NSView {
    var onClick: (() -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if hit is NSButton || hit is NSText || (hit as? NSTextField)?.isEditable == true { return hit }
        return self
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }
}

/// A button only a mouse click from the hardware triggers. It has no action, so an Accessibility
/// press (how odax and other agents press buttons) does nothing; the check runs on the mouseDown
/// event itself and on where the mouse is let go. A program with Accessibility permission can
/// still post hardware-level clicks; nothing in user space stops that.
final class HardwareClickButton: NSButton {
    var onHardwareClick: () -> Void = {}

    override func accessibilityPerformPress() -> Bool { false }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)  // tracks the mouse until it is let go
        let hardware = event.cgEvent?.getIntegerValueField(.eventSourceStateID) == Int64(CGEventSourceStateID.hidSystemState.rawValue)
        guard let window, isEnabled, !isHidden else { return }
        let inside = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        if hardware && inside { onHardwareClick() } else { log("confirm ignored: hardware \(hardware), released inside \(inside)") }
    }
}

final class Orb: NSView {
    private let gradient = CAGradientLayer()
    private let icon = NSImageView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        gradient.colors = [NSColor(srgbRed: 0.47, green: 0.80, blue: 1, alpha: 1).cgColor,
                           NSColor(srgbRed: 0.11, green: 0.42, blue: 0.96, alpha: 1).cgColor]
        gradient.startPoint = CGPoint(x: 0.2, y: 1)
        gradient.endPoint = CGPoint(x: 0.8, y: 0)
        layer?.addSublayer(gradient)
        icon.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "OpenDive")
        icon.symbolConfiguration = .init(pointSize: 14, weight: .semibold)
        icon.contentTintColor = .white
        addSubview(icon)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        gradient.frame = bounds
        gradient.cornerRadius = bounds.width / 2
        icon.frame = bounds
    }

    /// Breathes while it listens or works.
    func setActive(_ on: Bool) {
        if !on { gradient.removeAnimation(forKey: "pulse"); return }
        guard gradient.animation(forKey: "pulse") == nil else { return }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 1
        a.toValue = 0.5
        a.duration = 0.7
        a.autoreverses = true
        a.repeatCount = .infinity
        gradient.add(a, forKey: "pulse")
    }
}

/// Top right, like Siri. Collapsed: the orb, the latest line and a stop button. Clicked: the
/// recent lines and a field to type a request. It never activates OpenDive, so the app in
/// front keeps its focus and is the one a typed request acts on.
final class Overlay: NSObject, NSTextFieldDelegate {
    private let panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 46),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let bg = NSVisualEffectView()
    private let click = ClickView()
    private let orb = Orb(frame: .zero)
    private let line = NSTextField(wrappingLabelWithString: "")
    private let history = NSTextField(wrappingLabelWithString: "")
    private let field = NSTextField()
    private let button = NSButton()
    private let confirmButton = HardwareClickButton(title: "Confirm", target: nil, action: nil)
    private var hideWork: DispatchWorkItem?
    /// A step waits for the owner's click on Confirm.
    private(set) var asking = false
    /// true only for a real mouse click on Confirm; false when the request is stopped instead.
    var onConfirm: (Bool) -> Void = { _ in }
    private(set) var expanded = false
    /// Listening or working: the button stops it instead of closing the overlay.
    var busy: () -> Bool = { false }
    var onStop: () -> Void = {}
    /// False when the request cannot be taken now; the field then keeps the text.
    var onSubmit: (String) -> Bool = { _ in true }

    override init() {
        super.init()
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        bg.material = .hudWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.masksToBounds = true
        panel.contentView = bg
        click.frame = bg.bounds
        click.autoresizingMask = [.width, .height]
        click.onClick = { [weak self] in self?.expand() }
        bg.addSubview(click)
        for label in [line, history] {
            label.isSelectable = false
            label.textColor = .labelColor
            label.lineBreakMode = .byWordWrapping
            label.cell?.truncatesLastVisibleLine = true
        }
        line.font = .systemFont(ofSize: 13, weight: .medium)
        line.maximumNumberOfLines = 3
        history.font = .systemFont(ofSize: 13)
        history.textColor = .secondaryLabelColor
        field.font = .systemFont(ofSize: 15)
        field.placeholderString = "Talk or type"
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.delegate = self
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.contentTintColor = .labelColor
        button.target = self
        button.action = #selector(stopOrClose)
        confirmButton.bezelStyle = .rounded
        confirmButton.keyEquivalent = ""
        confirmButton.onHardwareClick = { [weak self] in self?.answer(true) }
        confirmButton.isHidden = true
        for v in [orb, line, history, field, button, confirmButton] as [NSView] { click.addSubview(v) }
        // Clicking into another app closes the field instead of leaving it up.
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel,
                                               queue: .main) { [weak self] _ in
            guard let self, self.expanded else { return }
            self.collapse(hide: true)
        }
    }

    /// Shows `lines`, newest last. `linger` hides the overlay that many seconds later unless it is open.
    func show(_ lines: [String], linger: Double? = nil) {
        hideWork?.cancel()
        line.stringValue = lines.suffix(2).joined(separator: "\n")  // the request and its step, or the answer and its time
        history.stringValue = lines.suffix(6).joined(separator: "\n")
        relayout()
        panel.orderFrontRegardless()
        guard let linger, !expanded else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.expanded, !self.busy() else { return }
            self.panel.orderOut(nil)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + linger, execute: work)
    }

    /// Opens the field. The panel takes the keyboard; the app in front stays active.
    func expand() {
        hideWork?.cancel()
        expanded = true
        relayout()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    /// Back to one line, giving the keyboard back to the app in front.
    func collapse(hide: Bool) {
        expanded = false
        field.stringValue = ""
        panel.orderOut(nil)  // ordering out is what drops key status
        if hide && !busy() { return }
        relayout()
        panel.orderFrontRegardless()
    }

    /// The orb and button follow the busy state; call when it changes.
    func refresh() {
        guard panel.isVisible else { return }
        relayout()
    }

    @objc private func stopOrClose() {
        if asking { answer(false) }
        if busy() { onStop() } else { collapse(hide: true) }
    }

    /// Shows a Confirm button beside the latest line; `onConfirm` gets the answer.
    func ask() {
        hideWork?.cancel()
        asking = true
        relayout()
        panel.orderFrontRegardless()
    }

    /// Hides the Confirm button, e.g. when odrun stopped waiting.
    func endAsk() {
        asking = false
        refresh()
    }

    private func answer(_ yes: Bool) {
        guard asking else { return }
        asking = false
        relayout()
        onConfirm(yes)
    }


    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { collapse(hide: true) } else if onSubmit(text) { collapse(hide: false) }
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            collapse(hide: true)
            return true
        }
        return false
    }

    private func relayout() {
        let width: CGFloat = 420, row: CGFloat = 46, pad: CGFloat = 8, orbSize: CGFloat = 30, buttonSize: CGFloat = 26
        let confirmW: CGFloat = asking ? 86 : 0
        let textX = pad + orbSize + 10, textW = width - textX - buttonSize - pad - 10 - confirmW
        let working = busy()
        orb.setActive(working)
        button.image = NSImage(systemSymbolName: working ? "stop.circle.fill" : "xmark.circle.fill",
                               accessibilityDescription: working ? "Stop" : "Close")
        button.symbolConfiguration = .init(pointSize: 22, weight: .regular)
        button.toolTip = working ? "Stop (or press Escape twice)" : "Close"
        line.isHidden = expanded
        field.isHidden = !expanded
        history.isHidden = !expanded || history.stringValue.isEmpty
        var height = row, rowY: CGFloat = 0
        if expanded {
            history.preferredMaxLayoutWidth = width - 28
            let h = history.isHidden ? 0 : min(history.sizeThatFits(NSSize(width: width - 28, height: 400)).height, 240)
            if h > 0 { height = row + h + 12; history.frame = NSRect(x: 14, y: row, width: width - 28, height: h) }
            field.frame = NSRect(x: textX, y: (row - 22) / 2, width: textW, height: 22)
        } else {
            line.preferredMaxLayoutWidth = textW
            let h = line.sizeThatFits(NSSize(width: textW, height: 200)).height
            height = max(row, h + 22)
            rowY = (height - row) / 2
            line.frame = NSRect(x: textX, y: (height - h) / 2, width: textW, height: h)
        }
        orb.frame = NSRect(x: pad, y: rowY + (row - orbSize) / 2, width: orbSize, height: orbSize)
        button.frame = NSRect(x: width - pad - buttonSize - 2, y: rowY + (row - buttonSize) / 2, width: buttonSize, height: buttonSize)
        confirmButton.isHidden = !asking || expanded
        confirmButton.frame = NSRect(x: button.frame.minX - confirmW - 4, y: rowY + (row - 28) / 2, width: confirmW, height: 28)
        bg.layer?.cornerRadius = 23
        let screen = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        panel.setFrame(NSRect(x: screen.maxX - width - 12, y: screen.maxY - height - 10, width: width, height: height),
                       display: true)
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
    private var loudAt = Date.distantPast

    func reset() { lock.lock(); peak = 0; buffers = 0; loudAt = .distantPast; lock.unlock() }

    /// A buffer counts as speech when it reaches a tenth of the loudest one so far, low enough
    /// that a word trailing off still counts.
    func add(_ buf: AVAudioPCMBuffer) {
        var p: Float = 0
        if let ch = buf.floatChannelData?[0] { for i in 0..<Int(buf.frameLength) { p = max(p, abs(ch[i])) } }
        lock.lock()
        peak = max(peak, p)
        if p >= max(0.01, peak / 10) { loudAt = Date() }
        buffers += 1
        lock.unlock()
    }

    /// When the microphone last heard speech.
    var lastLoud: Date { lock.lock(); defer { lock.unlock() }; return loudAt }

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
    /// When the transcript last changed; a pause before letting go means it is already complete.
    private var changedAt = Date.distantPast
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
        changedAt = .distantPast
        finished = nil
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        req.contextualStrings = ["Dive", "OpenDive"]  // the always-on wake word
        request = req
        box.set(req)
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.session == mine else { return }
                if let result {
                    // After a pause the recognizer can finish with an empty transcript;
                    // keep what it already heard.
                    let heard = result.bestTranscription.formattedString
                    if !heard.isEmpty && heard != self.text { self.text = heard; self.changedAt = Date() }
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

    /// Stops the microphone and calls `done` with the transcript. When the speaker went quiet
    /// `settled` seconds before letting go and the transcript changed after their last sound, it
    /// already holds every word and goes at once; otherwise the final transcript, or the latest
    /// partial one if the recognizer has not finished within `wait` seconds.
    func stop(wait: Double = 1.2, settled: Double = 0.26, done: @escaping (String) -> Void) {
        let mine = session
        engine.stop()
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
        request?.endAudio()
        let silent = Date().timeIntervalSince(level.lastLoud)
        let caughtUp = changedAt > level.lastLoud
        log("audio: \(level.summary); quiet for \(String(format: "%.2f", min(silent, 99)))s, transcript caught up \(caughtUp)")
        finished = done
        if !text.isEmpty && silent >= settled && caughtUp {
            finish(mine)
            return
        }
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
    /// odrun waits for the owner's click before a step that sends, buys or publishes.
    var onConfirm: (String) -> Void = { _ in }
    /// The id of odrun's open confirm request; the answer echoes it.
    private var asked: Int?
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
            if let ask = obj["confirm"] as? String { self.asked = obj["id"] as? Int; self.onConfirm(ask); return }
            self.asked = nil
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

    /// Answers odrun's confirm request.
    func confirm(_ yes: Bool) {
        guard let id = asked, var data = try? JSONSerialization.data(withJSONObject: ["confirm": yes, "id": id]) else { return }
        asked = nil
        data.append(0x0A)
        try? stdin?.write(contentsOf: data)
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
    let overlay = Overlay()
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
    var confirmTimer: DispatchWorkItem?
    var statusMenu = NSMenu()
    var recordingSince = Date()
    var giveUp: DispatchWorkItem?

    func applicationDidFinishLaunching(_ note: Notification) {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "OpenDive")
        status.button?.target = self
        status.button?.action = #selector(statusClicked)
        status.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        let menu = NSMenu()
        menu.addItem(withTitle: "Click to talk or type; hold ⇧⌘Space to talk", action: nil, keyEquivalent: "")
        menu.addItem(withTitle: "Type a request…", action: #selector(typeRequest), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: keyStatus(), action: nil, keyEquivalent: "")
        menu.addItem(withTitle: "Quit OpenDive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusMenu = menu

        lastOther = NSWorkspace.shared.frontmostApplication
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if let app, app.processIdentifier != getpid() { self?.lastOther = app }
        }
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.keyCode == UInt16(kVK_Escape), self.runner.busy || self.listening || self.listener.continuous else { return }
            if Date().timeIntervalSince(self.lastEscape) < 0.6 {
                self.stop()
                self.lastEscape = .distantPast
            } else {
                self.lastEscape = Date()
            }
        }

        overlay.busy = { [weak self] in
            guard let self else { return false }
            return self.runner.busy || self.listening  // always-on idle hides; tap the hotkey to stop it
        }
        overlay.onStop = { [weak self] in self?.stop() }
        overlay.onConfirm = { [weak self] yes in
            log("confirm: \(yes ? "clicked" : "declined")")
            self?.endAsk()
            self?.runner.confirm(yes)
        }
        runner.onConfirm = { [weak self] ask in
            guard let self else { return }
            log("asks to confirm: \(ask)")
            self.endAsk()
            self.say("Confirm: \(ask)?")
            self.overlay.ask()
            // odrun stops waiting after 30s; the button goes a little before, so no click lands late.
            let work = DispatchWorkItem { [weak self] in self?.endAsk() }
            self.confirmTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 28, execute: work)
        }
        overlay.onSubmit = { [weak self] text in
            guard let self else { return false }
            if self.runner.busy { self.say("Still working on the last request; stop it first", linger: 3); return false }
            if self.listening && self.listener.continuous { self.endClickListening() }
            let front = NSWorkspace.shared.frontmostApplication
            self.target = front?.processIdentifier == getpid() ? self.lastOther : front
            self.released = Date()
            self.submit(text, spoken: false)
            return true
        }
        listener.onGiveUp = { [weak self] why in
            log(why)
            self?.stopAlways()
            self?.say(why, linger: 6)
        }
        listener.onPartial = { [weak self] text in
            guard let self, !self.runner.busy else { return }
            if self.listening && self.listener.continuous { self.armGiveUp() }  // a click's request is still coming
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
            self?.endAsk()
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
        overlay.show(lines, linger: linger)
    }

    func startListening() {
        guard !listening, !runner.busy else { return }
        target = NSWorkspace.shared.frontmostApplication
        lines = []
        do {
            try listener.start()
            listening = true
            recordingSince = Date()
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
            addressedUntil = Date() + 8
            say("Always listening: start with \"Dive…\". Tap ⇧⌘Space or press Escape twice to stop", linger: 4)
            log("always listening on")
        } catch {
            log("listen failed: \(error.localizedDescription)")
            say(error.localizedDescription, linger: 6)
        }
    }

    func stopAlways() {
        giveUp?.cancel()
        listening = false  // a click's listening runs in the same continuous mode
        listener.stopContinuous()
        status.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "OpenDive")
        lines = []
        say("Stopped listening", linger: 2)
        log("always listening off")
    }

    /// Always-on acts only on speech meant for it, like "Hey Siri": a sentence that starts with
    /// "Dive" or "Open Dive", or any sentence while `addressedUntil` holds (just after turning it on,
    /// after "Dive" alone, or after OpenDive asks a question). Without this it answered 59 overheard
    /// sentences in 30 minutes aloud and pressed a terminal tab on 8 of them.
    var addressedUntil = Date.distantPast
    static let wakeWord = try! NSRegularExpression(pattern: #"^\W*((hey|ok|okay)\W+)?(open\W*dive|dive)\b\W*"#,
                                                    options: .caseInsensitive)

    /// One utterance in always-on mode, acted on in whatever app is in front now.
    func heardAlways(_ text: String) {
        var goal = text
        if let m = Self.wakeWord.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r = Range(m.range, in: text) {
            goal = String(text[r.upperBound...])
            if goal.isEmpty { addressedUntil = Date() + 8; say("Listening…", linger: 8); log("wake word"); return }
        } else if Date() > addressedUntil {
            log("ignored, not addressed: \"\(text)\""); return
        }
        guard !runner.busy else { log("ignored while busy: \"\(text)\""); return }
        addressedUntil = .distantPast
        target = NSWorkspace.shared.frontmostApplication
        released = Date()
        submit(goal)
    }

    /// The microphone can take most of a second to start (0.81s with EarPods after hours idle),
    /// so a short hold may end before any audio arrives: keep recording until 0.6s are captured.
    func stopListening() {
        guard listening else { return }
        listening = false
        released = Date()
        overlay.refresh()
        let tail = max(0, 0.6 - Date().timeIntervalSince(recordingSince))
        DispatchQueue.main.asyncAfter(deadline: .now() + tail) { [weak self] in
            self?.listener.stop { text in
                guard let self else { return }
                log(String(format: "transcript ready %.0f ms after letting go", Date().timeIntervalSince(self.released) * 1000))
                self.submit(text)
            }
        }
    }

    /// The menu-bar icon: a click starts listening for one request and opens the field to
    /// type one instead, like Siri; a click while it listens or works stops it. Right-click
    /// or Control-click shows the menu.
    @objc func statusClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            status.menu = statusMenu
            status.button?.performClick(nil)
            status.menu = nil
            return
        }
        if runner.busy || listening || listener.continuous { stop(); return }
        let front = NSWorkspace.shared.frontmostApplication
        target = front?.processIdentifier == getpid() ? lastOther : front
        lines = []
        do {
            try listener.startContinuous { [weak self] text in
                guard let self, self.listening else { return }
                self.endClickListening()
                self.released = Date()
                self.submit(text)
            }
            listening = true
            log("click: listening for one request")
            say("Listening… or type")
            overlay.expand()
            armGiveUp()
        } catch {
            log("listen failed: \(error.localizedDescription)")
            say(error.localizedDescription, linger: 6)
        }
    }

    /// A click's listening ends 8s after the click or after the last words heard, so a request
    /// still being spoken is never cut off.
    func armGiveUp() {
        giveUp?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.listening, !self.runner.busy else { return }
            self.endClickListening()
            self.say("Didn't hear anything", linger: 2)
        }
        giveUp = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
    }

    func endClickListening() {
        giveUp?.cancel()
        listening = false
        listener.stopContinuous()
        overlay.refresh()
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
        do {
            try runner.send(app: target, goal: goal, context: context)
            overlay.show(lines)
        } catch {
            say("Could not run: \(error.localizedDescription)", linger: 6)
        }
    }

    func finished(_ r: [String: Any]) {
        let reply = ((r["said"] as? [String]) ?? []).joined(separator: " ")
        lastExchange = (r["status"] as? String) == "done"
            ? (goal: lastGoal, reply: reply.isEmpty ? "(it did that)" : reply, at: Date()) : nil
        if listener.continuous && reply.hasSuffix("?") { addressedUntil = Date() + 8 }  // answer without "Dive"
        let status = r["status"] as? String ?? "?"
        let since = Date().timeIntervalSince(released)
        if status == "done" {
            let said = !((r["said"] as? [String]) ?? []).isEmpty
            say(String(format: "%.1fs", since), linger: said ? 8 : 4)
        } else {
            let why: String
            switch status {
            case "max_turns": why = "Gave up after 4 tries"
            case "fail you took over": why = "Stopped: you took over"
            case "fail the model wrote no command", "empty reply": why = "I can't do that from this screen yet"
            default: why = "Stopped: \(status)"
            }
            say(why, linger: 6)
        }
    }

    @objc func typeRequest() {
        overlay.expand()
    }

    /// Takes the Confirm button down and forgets its timer.
    func endAsk() {
        confirmTimer?.cancel()
        confirmTimer = nil
        overlay.endAsk()
    }

    /// The stop button and Escape twice: stop the request, or else stop listening.
    func stop() {
        endAsk()
        if runner.busy { runner.stop(); say("Stopped", linger: 2) }
        else if listener.continuous { stopAlways() }
        else if listening { giveUp?.cancel(); listening = false; listener.stopContinuous(); say("Stopped listening", linger: 2) }
    }
}

signal(SIGPIPE, SIG_IGN)  // a write to odrun's dead stdin pipe must throw, not kill the app
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
