// dji-mic-wetype-dictation: on-demand helper that turns the end of a WeType
// dictation into a short, one-shot Karabiner "send with Enter" window.
//
//   dji-mic-wetype-dictation watch    follow one dictation; arm the deadline when it closes
//   dji-mic-wetype-dictation dismiss  the send window was used (DJI send / Enter / Esc)
//   dji-mic-wetype-dictation cancel   Esc while dictating: drop the session
//
// Karabiner owns key injection and deadline consumption; this process only
// observes WeType's recording power assertion, arms/clears the deadline, and
// shows the ready HUD. Diagnostics:
//   log stream --predicate 'subsystem == "dji-mic-wetype-dictation"'

import AppKit
import AudioToolbox
import IOKit.pwr_mgt
import os

enum Config {
    static let weTypeBundleId = "com.tencent.inputmethod.wetype"
    static let recordingAssertionName = "WeType Voice Input Recording"
    static let toolName = "dji-mic-wetype-dictation"
    /// Epoch ms until which a DJI press sends Enter (read by the Karabiner rule).
    static let deadlineVariable = "wetype_send_until"
    /// 1 from a DJI press until the session arms or the user presses Esc.
    static let watchingVariable = "wetype_watching"
    static let dismissNotification = Notification.Name("dji-mic-wetype-dictation.dismiss")
    static let cancelNotification = Notification.Name("dji-mic-wetype-dictation.cancel")
    static let pollInterval: TimeInterval = 0.025
    static let karabinerAckTimeout: TimeInterval = 1.0
    static let readySound = URL(fileURLWithPath: "/System/Library/Sounds/Glass.aiff")
}

let log = Logger(subsystem: Config.toolName, category: "session")

func nowMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }

// MARK: - System probes

@_silgen_name("IOPMCopyAssertionsByProcess")
func IOPMCopyAssertionsByProcess(_ result: UnsafeMutablePointer<Unmanaged<CFDictionary>?>) -> IOReturn

/// Whether `pid` holds WeType's recording assertion; nil when the query fails.
func recordingAssertionHeld(by pid: pid_t) -> Bool? {
    var unmanaged: Unmanaged<CFDictionary>?
    let status = IOPMCopyAssertionsByProcess(&unmanaged)
    guard status == kIOReturnSuccess, let byPid = unmanaged?.takeRetainedValue() as NSDictionary? else {
        log.error("IOPMCopyAssertionsByProcess failed: \(status, privacy: .public)")
        return nil
    }
    let assertions = byPid[NSNumber(value: pid)] as? [[String: Any]] ?? []
    return assertions.contains { ($0["AssertName"] as? String) == Config.recordingAssertionName }
}

/// Non-directory executable path (following symlinks); rejects directories that
/// merely carry the +x search bit.
private func isExecutableFile(atPath path: String) -> Bool {
    var isDirectory: ObjCBool = false
    let fileManager = FileManager.default
    return fileManager.fileExists(atPath: path, isDirectory: &isDirectory)
        && !isDirectory.boolValue
        && fileManager.isExecutableFile(atPath: path)
}

/// Set Karabiner variables and wait for karabiner_cli to echo them back as set.
/// karabiner_cli exits 0 even on failure, so the --verbose echo is the only
/// acknowledgement.
func setKarabinerVariables(_ values: [String: Int64]) -> Bool {
    guard let cliPath = KarabinerCLI.resolve(isExecutable: isExecutableFile(atPath:)) else {
        let checked = KarabinerCLI.candidatePaths.joined(separator: ", ")
        log.error("karabiner_cli not found (checked: \(checked, privacy: .public))")
        return false
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: cliPath)
    process.arguments = ["--set-variables-from-stdin", "--verbose"]
    let stdin = Pipe(), stdout = Pipe()
    process.standardInput = stdin
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    do {
        try process.run()
    } catch {
        log.error("karabiner_cli launch failed at \(cliPath, privacy: .public): \(error.localizedDescription, privacy: .public)")
        return false
    }
    let line = (try? JSONSerialization.data(withJSONObject: values)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    stdin.fileHandleForWriting.write(Data((line + "\n").utf8))
    try? stdin.fileHandleForWriting.close()
    guard exited.wait(timeout: .now() + Config.karabinerAckTimeout) == .success else {
        process.terminate()
        log.error("karabiner_cli timed out setting \(line, privacy: .public)")
        return false
    }
    let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    let acked = output.split(separator: "\n").contains { echoed in
        guard let object = try? JSONSerialization.jsonObject(with: Data(echoed.utf8)) as? [String: Any] else { return false }
        return values.allSatisfy { (object[$0.key] as? NSNumber)?.int64Value == $0.value }
    }
    if !acked { log.error("karabiner_cli did not acknowledge \(line, privacy: .public)") }
    return acked
}

/// Whether WeType's voice panel is on screen: a WeType window floating above
/// pop-up menus (its settings, clipboard and recorder windows sit far lower).
/// Window metadata only, so no Screen Recording permission is involved; nil
/// when the window server query fails.
func voicePanelOnScreen(pid: pid_t) -> Bool? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] else { return nil }
    let floor = Int(CGWindowLevelForKey(.popUpMenuWindow))
    return list.contains { window in
        (window[kCGWindowOwnerPID as String] as? pid_t) == pid && (window[kCGWindowLayer as String] as? Int ?? 0) > floor
    }
}

// MARK: - Ready HUD

/// Mirrors WeType's own voice panel (geometry, colors and motion read from WeType
/// 3.0.1's VoiceInputPanel / VoiceRippleView): a gradient green capsule whose
/// bottom sits 34 pt above the screen bottom, with a grey bubble 6 pt above it.
/// The capsule shows a return glyph instead of WeType's microphone.
final class ReadyHud {
    private enum Style {
        static let gradientTop = NSColor(srgbRed: 0, green: 212 / 255, blue: 142 / 255, alpha: 1)
        static let gradientBottom = NSColor(srgbRed: 35 / 255, green: 200 / 255, blue: 145 / 255, alpha: 1)
        static let bubble = NSColor(white: 0.40, alpha: 0.95)
        static let panelSize = NSSize(width: 200, height: 120)
        /// WeType: shadowPaddingBottom 30 + bottomInsetGap 6 + tipBubbleHeight 22 + stackGap 6,
        /// minus the 30 pt of window shadow padding below the screen edge.
        static let capsuleBottom: CGFloat = 34
        static let capsuleSize = NSSize(width: 88, height: 36)
        static let capsuleCollapsedWidth: CGFloat = 54
        static let bubbleGap: CGFloat = 6
        static let bubbleHeight: CGFloat = 36
        static let bubblePadding: CGFloat = 14
        static let tailSize = NSSize(width: 10, height: 5)
        static let font = NSFont.systemFont(ofSize: 13, weight: .regular)
        /// WeType animateRippleVisibility: 60 Hz timer, 0.3 s, ease-in-out quad.
        static let visibilityDuration: CFTimeInterval = 0.3
        static let frameInterval: TimeInterval = 1.0 / 60
        /// One pulse travels from the glyph outward across the dots.
        static let dotPulseDuration: CFTimeInterval = 0.5
        static let dotPulseStagger: CFTimeInterval = 0.12
    }

    private let panel: NSPanel
    private let label = NSTextField(labelWithString: "")
    private let capsule: CapsuleView
    private let bubble: BubbleView
    private let expiryMs: Int64
    private var visibilityTimer: Timer?

    init(expiryMs: Int64) {
        self.expiryMs = expiryMs
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: Style.panelSize),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let content = NSView(frame: NSRect(origin: .zero, size: Style.panelSize))
        let capsuleFrame = NSRect(x: (Style.panelSize.width - Style.capsuleSize.width) / 2, y: Style.capsuleBottom,
                                  width: Style.capsuleSize.width, height: Style.capsuleSize.height)
        capsule = CapsuleView(frame: capsuleFrame, top: Style.gradientTop, bottom: Style.gradientBottom)
        capsule.addSubview(Self.makeGlyphs(frame: capsule.bounds))
        content.addSubview(capsule)

        label.font = Style.font
        label.textColor = .white
        label.alignment = .center
        // Size the bubble for the widest countdown text so it never jitters.
        label.stringValue = Self.text(remaining: 4)
        let bubbleWidth = ceil(label.intrinsicContentSize.width) + Style.bubblePadding * 2
        bubble = BubbleView(frame: NSRect(x: (Style.panelSize.width - bubbleWidth) / 2,
                                          y: capsuleFrame.maxY + Style.bubbleGap,
                                          width: bubbleWidth, height: Style.bubbleHeight),
                            color: Style.bubble, tail: Style.tailSize)
        let labelHeight = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: 0, y: Style.tailSize.height + (Style.bubbleHeight - Style.tailSize.height - labelHeight) / 2,
                             width: bubbleWidth, height: labelHeight)
        bubble.addSubview(label)
        content.addSubview(bubble)
        panel.contentView = content
    }

    func show() {
        refresh()
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        panel.setFrameOrigin(NSPoint(x: screen.frame.midX - Style.panelSize.width / 2, y: screen.visibleFrame.minY))
        apply(width: Style.capsuleCollapsedWidth, alpha: 0)
        panel.orderFrontRegardless()
        animateVisibility(toVisible: true, completion: {})
        // AudioServices plays asynchronously; NSSound.play() blocks the main thread
        // for ~100 ms on first use, which would eat the expand animation.
        var sound: SystemSoundID = 0
        if AudioServicesCreateSystemSoundID(Config.readySound as CFURL, &sound) == noErr {
            AudioServicesPlaySystemSound(sound)
        }
    }

    /// Collapse and fade out like WeType's panel, then call `completion`.
    func hide(completion: @escaping () -> Void) {
        animateVisibility(toVisible: false) { [panel] in
            panel.orderOut(nil)
            completion()
        }
    }

    func refresh() {
        label.stringValue = Self.text(remaining: max(0, (expiryMs - nowMs() + 999) / 1000))
    }

    private static func text(remaining: Int64) -> String { "按 DJI 发送 · \(remaining)s" }

    /// Frame-driven like WeType: interpolate capsule width and alpha from their
    /// current values with ease-in-out quad over `visibilityDuration`.
    private func animateVisibility(toVisible: Bool, completion: @escaping () -> Void) {
        visibilityTimer?.invalidate()
        let fromWidth = capsule.capsuleWidth, fromAlpha = capsule.alphaValue
        let toWidth = toVisible ? Style.capsuleSize.width : Style.capsuleCollapsedWidth
        let toAlpha: CGFloat = toVisible ? 1 : 0
        // Start the clock on the first frame: the first show can stall the main
        // thread (window creation, sound load), which would otherwise skip the motion.
        var start: CFTimeInterval?
        let timer = Timer(timeInterval: Style.frameInterval, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            let now = CACurrentMediaTime()
            let t = min((now - (start ?? now)) / Style.visibilityDuration, 1)
            if start == nil { start = now }
            let eased = t < 0.5 ? 2 * t * t : 1 - 0.5 * (2 - 2 * t) * (2 - 2 * t)
            self.apply(width: fromWidth + (toWidth - fromWidth) * eased,
                       alpha: fromAlpha + (toAlpha - fromAlpha) * eased)
            if t >= 1 {
                timer.invalidate()
                completion()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        visibilityTimer = timer
    }

    private func apply(width: CGFloat, alpha: CGFloat) {
        capsule.capsuleWidth = width
        capsule.alphaValue = alpha
        bubble.alphaValue = alpha
    }

    /// Return glyph plus four dots per side; a pulse ripples outward across the dots.
    private static func makeGlyphs(frame: NSRect) -> NSView {
        let view = NSView(frame: frame)
        view.wantsLayer = true
        let center = NSPoint(x: frame.width / 2, y: frame.height / 2)
        if let glyph = NSImage(systemSymbolName: "return", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .semibold)) {
            let icon = NSImageView(image: glyph)
            icon.contentTintColor = .white
            icon.sizeToFit()
            icon.setFrameOrigin(NSPoint(x: center.x - icon.frame.width / 2, y: center.y - icon.frame.height / 2))
            view.addSubview(icon)
        }
        let diameter: CGFloat = 3
        let start = CACurrentMediaTime()
        for index in 0..<4 {
            let offset = 15 + CGFloat(index) * 5
            for x in [center.x - offset, center.x + offset] {
                let dot = CALayer()
                dot.frame = NSRect(x: x - diameter / 2, y: center.y - diameter / 2, width: diameter, height: diameter)
                dot.cornerRadius = diameter / 2
                dot.backgroundColor = NSColor.white.cgColor
                dot.opacity = 0.35
                let pulse = CABasicAnimation(keyPath: "opacity")
                pulse.fromValue = 0.35
                pulse.toValue = 1.0
                pulse.duration = Style.dotPulseDuration
                pulse.autoreverses = true
                pulse.repeatCount = .infinity
                pulse.beginTime = start + Double(index) * Style.dotPulseStagger
                pulse.fillMode = .backwards
                dot.add(pulse, forKey: "pulse")
                view.layer?.addSublayer(dot)
            }
        }
        return view
    }
}

/// Gradient capsule drawn at `capsuleWidth`, centered in its bounds; subviews
/// are clipped to the capsule so the glyphs never spill past a collapsed edge.
private final class CapsuleView: NSView {
    private let gradient: NSGradient
    private let clip = CAShapeLayer()

    var capsuleWidth: CGFloat {
        didSet { needsDisplay = true; updateClip() }
    }

    init(frame: NSRect, top: NSColor, bottom: NSColor) {
        gradient = NSGradient(starting: bottom, ending: top)!
        capsuleWidth = frame.width
        super.init(frame: frame)
        wantsLayer = true
        layer?.mask = clip
        updateClip()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private var capsuleRect: NSRect {
        NSRect(x: (bounds.width - capsuleWidth) / 2, y: 0, width: capsuleWidth, height: bounds.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        // NSGradient angle 90 runs bottom -> top.
        gradient.draw(in: NSBezierPath(roundedRect: capsuleRect, xRadius: bounds.height / 2, yRadius: bounds.height / 2),
                      angle: 90)
    }

    private func updateClip() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clip.frame = bounds
        clip.path = CGPath(roundedRect: capsuleRect, cornerWidth: bounds.height / 2, cornerHeight: bounds.height / 2,
                           transform: nil)
        CATransaction.commit()
    }
}

/// Rounded bubble with a small tail pointing down at the pill.
private final class BubbleView: NSView {
    private let color: NSColor
    private let tail: NSSize

    init(frame: NSRect, color: NSColor, tail: NSSize) {
        self.color = color
        self.tail = tail
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        let body = NSRect(x: 0, y: tail.height, width: bounds.width, height: bounds.height - tail.height)
        let path = NSBezierPath(roundedRect: body, xRadius: 12, yRadius: 12)
        path.move(to: NSPoint(x: bounds.midX - tail.width / 2, y: tail.height))
        path.line(to: NSPoint(x: bounds.midX, y: 0))
        path.line(to: NSPoint(x: bounds.midX + tail.width / 2, y: tail.height))
        path.close()
        color.setFill()
        path.fill()
    }
}

// MARK: - Watch

/// Runtime files live next to the binary's install location, independent of
/// the caller's environment (Karabiner spawns with a minimal one).
func runtimeDirectory() -> URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Config.toolName, isDirectory: true)
}

final class Watcher {
    private let weType: NSRunningApplication
    private var lockFd: Int32
    private var session: Session
    private var hud: ReadyHud?
    private var timer: Timer?

    init(weType: NSRunningApplication, lockFd: Int32) {
        self.weType = weType
        self.lockFd = lockFd
        session = Session(nowMs: nowMs())
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        log.notice("watch started: wetype=\(weType.processIdentifier) front=\(front ?? -1)")
    }

    func start() {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [unowned self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let pid = app?.processIdentifier, pid != ownPid else { return }
            dispatch(.appActivated(pid: pid, nowMs: nowMs()))
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Config.dismissNotification, object: nil, queue: .main
        ) { [unowned self] _ in dispatch(.dismissRequested) }
        DistributedNotificationCenter.default().addObserver(
            forName: Config.cancelNotification, object: nil, queue: .main
        ) { [unowned self] _ in dispatch(.cancelRequested) }

        let timer = Timer(timeInterval: Config.pollInterval, repeats: true) { [unowned self] _ in tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    private func tick() {
        let pid = weType.processIdentifier
        let alive = !weType.isTerminated && kill(pid, 0) == 0
        let held = recordingAssertionHeld(by: pid)
        dispatch(.tick(Sample(nowMs: nowMs(),
                              assertionHeld: held,
                              weTypeAlive: alive,
                              frontmostPid: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                              voicePanelVisible: needsPanelSample(assertionHeld: held) ? voicePanelOnScreen(pid: pid) : nil)))
        hud?.refresh()
    }

    /// The window list is only queried once the assertion is gone and the
    /// session is waiting for WeType's panel to close.
    private func needsPanelSample(assertionHeld: Bool?) -> Bool {
        switch session.phase {
        case .recording: return assertionHeld == false
        case .settling: return true
        default: return false
        }
    }

    private func dispatch(_ event: Event) {
        var pending = session.handle(event)
        while !pending.isEmpty {
            let effect = pending.removeFirst()
            switch effect {
            case let .armDeadline(expiryMs):
                let armed = setKarabinerVariables([Config.deadlineVariable: expiryMs, Config.watchingVariable: 0])
                pending += session.handle(.armResult(ok: armed))
            case .releaseLock:
                flock(lockFd, LOCK_UN)
                close(lockFd)
                lockFd = -1
            case let .showReady(expiryMs):
                log.notice("ready: send window until \(expiryMs)")
                hud = ReadyHud(expiryMs: expiryMs)
                hud?.show()
            case .clearDeadline:
                // A failed clear leaves Enter armed in whatever app is now focused; retry once.
                let cleared: [String: Int64] = [Config.deadlineVariable: 0, Config.watchingVariable: 0]
                if !setKarabinerVariables(cleared) && !setKarabinerVariables(cleared) {
                    log.error("could not clear \(Config.deadlineVariable, privacy: .public); it lapses at expiry")
                }
            case let .finish(reason):
                log.notice("watch finished: \(reason.rawValue, privacy: .public)")
                // The session is done; let a visible HUD play WeType's hide motion before exiting.
                guard let hud else {
                    // Never armed: drop the "watching" flag the DJI press set, so a
                    // later Esc elsewhere does not reach for a session. Best effort.
                    _ = setKarabinerVariables([Config.watchingVariable: 0])
                    exit(0)
                }
                hud.hide { exit(0) }
            }
        }
    }
}

func watch() -> Int32 {
    let directory = runtimeDirectory()
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch {
        log.error("cannot create \(directory.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        return 1
    }
    let lockPath = directory.appendingPathComponent("watch.lock").path
    let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
        log.error("cannot open lock: errno \(errno)")
        return 1
    }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        let err = errno
        close(fd)
        if err == EWOULDBLOCK {
            log.notice("watch skipped: another watcher tracks the current dictation")
            return 0
        }
        log.error("cannot lock: errno \(err)")
        return 1
    }
    guard let weType = NSRunningApplication.runningApplications(withBundleIdentifier: Config.weTypeBundleId)
        .first(where: { !$0.isTerminated })
    else {
        close(fd)
        log.notice("watch skipped: WeType is not running")
        return 0
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let watcher = Watcher(weType: weType, lockFd: fd)
    watcher.start()
    app.run()
    return 0
}

func post(_ name: Notification.Name) -> Int32 {
    DistributedNotificationCenter.default().postNotificationName(name, object: nil, userInfo: nil, deliverImmediately: true)
    return 0
}

switch CommandLine.arguments.dropFirst().first {
case "watch": exit(watch())
case "dismiss": exit(post(Config.dismissNotification))
case "cancel": exit(post(Config.cancelNotification))
default:
    FileHandle.standardError.write(Data("usage: \(Config.toolName) watch|dismiss|cancel\n".utf8))
    exit(64)
}
