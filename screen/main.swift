import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import ScreenCaptureKit
import UniformTypeIdentifiers

// MARK: - Config & Paths

enum Mode {
    case ring
    case status
    case timeline
    case overview
    case frame
    case syncVideo
    case ax
    case stopDaemon
}

struct Config {
    var mode: Mode = .ring
    var baseDir: String = FileManager.default.homeDirectoryForCurrentUser.path + "/Desktop/agy-screen"
    var ringDir: String = ""
    var eventsPath: String = ""
    var activityLogPath: String = ""
    var outDir: String = ""
    var fps: Double = 0.5
    var ringMinutes: Int = 10
    var maxWidth: Int = 1440
    var jpegQuality: Double = 0.72
    var diffThreshold: Double = 1.4
    var lastSeconds: Double = 180.0
    var atTs: Double? = nil
    var fromTs: Double? = nil
    var toTs: Double? = nil
    var audioPath: String = ""
    var cols: Int = 4
    var rows: Int = 2
    var silent: Bool = false

    mutating func finalizePaths() {
        if ringDir.isEmpty { ringDir = baseDir + "/ring" }
        if eventsPath.isEmpty { eventsPath = baseDir + "/events.jsonl" }
        if activityLogPath.isEmpty { activityLogPath = baseDir + "/activity.log" }
        if outDir.isEmpty { outDir = baseDir + "/views" }
    }
}

let kDaemonPidPath = "/tmp/agy-screen-daemon.pid"
let kPausedFlagPath = "/tmp/agy-screen-paused"
let kInvertGlowFlagPath = "/tmp/agy-screen-glow-on-active"

struct ScreenEvent: Codable {
    let ts: Double
    let path: String
    let app: String
    let bundleId: String
    let window: String
    let focusedRole: String
    let focusedText: String
    let diff: Double
}

func isProcessAlive(_ pid: Int32) -> Bool {
    guard pid > 0 else { return false }
    return kill(pid, 0) == 0
}

func readDaemonPid() -> Int32? {
    guard let s = try? String(contentsOfFile: kDaemonPidPath, encoding: .utf8),
          let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)),
          isProcessAlive(pid) else { return nil }
    return pid
}

func writeDaemonPid() {
    try? "\(getpid())\n".write(toFile: kDaemonPidPath, atomically: true, encoding: .utf8)
}

func isPaused() -> Bool {
    FileManager.default.fileExists(atPath: kPausedFlagPath)
}

func setPaused(_ paused: Bool) {
    if paused {
        try? "paused\n".write(toFile: kPausedFlagPath, atomically: true, encoding: .utf8)
    } else {
        try? FileManager.default.removeItem(atPath: kPausedFlagPath)
    }
}

func playSound(_ name: String, silent: Bool) {
    guard !silent else { return }
    DispatchQueue.main.async {
        NSSound(named: NSSound.Name(name))?.play()
    }
}

func formatHMS(_ ts: Double) -> String {
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "HH:mm:ss"
    return df.string(from: Date(timeIntervalSince1970: ts))
}

// MARK: - Lightweight Accessibility (AXUIElement) Reader

func axString(_ elem: AXUIElement, _ attr: String) -> String? {
    var val: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(elem, attr as CFString, &val)
    guard err == .success, let v = val else { return nil }
    if let s = v as? String { return s }
    if let url = v as? URL { return url.absoluteString }
    return nil
}

func axElement(_ elem: AXUIElement, _ attr: String) -> AXUIElement? {
    var val: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(elem, attr as CFString, &val)
    guard err == .success, let v = val else { return nil }
    return (v as! AXUIElement)
}

func axChildren(_ elem: AXUIElement) -> [AXUIElement] {
    var val: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(elem, kAXChildrenAttribute as CFString, &val)
    guard err == .success, let arr = val as? [AXUIElement] else { return [] }
    return arr
}

func cleanSnippet(_ s: String, limit: Int = 220) -> String {
    let collapsed = s
        .replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
        .replacingOccurrences(of: "\t", with: " ")
        .split(separator: " ", omittingEmptySubsequences: true)
        .joined(separator: " ")
    if collapsed.count <= limit { return collapsed }
    return String(collapsed.prefix(limit)) + "…"
}

struct AXSnapshot {
    let app: String
    let bundleId: String
    let window: String
    let focusedRole: String
    let focusedText: String
}

func captureFrontmostAX() -> AXSnapshot {
    var appName = "Unknown"
    var bundleId = ""
    var pid: pid_t = 0

    let getApp = {
        if let app = NSWorkspace.shared.frontmostApplication {
            appName = app.localizedName ?? "Unknown"
            bundleId = app.bundleIdentifier ?? ""
            pid = app.processIdentifier
        }
    }
    if Thread.isMainThread { getApp() } else { DispatchQueue.main.sync(execute: getApp) }

    guard pid > 0, AXIsProcessTrusted() else {
        return AXSnapshot(app: appName, bundleId: bundleId, window: "", focusedRole: "", focusedText: "")
    }

    let appElem = AXUIElementCreateApplication(pid)
    var winTitle = ""
    if let win = axElement(appElem, kAXFocusedWindowAttribute as String) {
        winTitle = axString(win, kAXTitleAttribute as String) ?? ""
        if let doc = axString(win, kAXDocumentAttribute as String), !doc.isEmpty, !winTitle.contains(doc) {
            winTitle = winTitle.isEmpty ? doc : "\(winTitle) (\(doc))"
        }
    }

    var focusedRole = ""
    var focusedText = ""
    if let focused = axElement(appElem, kAXFocusedUIElementAttribute as String) {
        focusedRole = axString(focused, kAXRoleAttribute as String) ?? ""
        let parts = [
            axString(focused, kAXTitleAttribute as String),
            axString(focused, kAXDescriptionAttribute as String),
            axString(focused, kAXSelectedTextAttribute as String),
            axString(focused, kAXValueAttribute as String),
        ].compactMap { $0 }.filter { !$0.isEmpty }
        if !parts.isEmpty {
            focusedText = cleanSnippet(parts.joined(separator: " | "), limit: 240)
        }
    }

    return AXSnapshot(
        app: appName,
        bundleId: bundleId,
        window: cleanSnippet(winTitle, limit: 160),
        focusedRole: focusedRole,
        focusedText: focusedText
    )
}

func dumpAXTree(maxLines: Int = 120, maxDepth: Int = 16) {
    let snap = captureFrontmostAX()
    print("App:     \(snap.app) (\(snap.bundleId))")
    print("Window:  \(snap.window)")
    if !snap.focusedRole.isEmpty || !snap.focusedText.isEmpty {
        print("Focused: [\(snap.focusedRole)] \(snap.focusedText)")
    }

    var pid: pid_t = 0
    if let app = NSWorkspace.shared.frontmostApplication { pid = app.processIdentifier }
    guard pid > 0, AXIsProcessTrusted() else {
        print("(Accessibility permission not granted)")
        return
    }
    let appElem = AXUIElementCreateApplication(pid)
    // Wake Chromium/Electron lazy Accessibility DOM tree on-demand for this dump
    AXUIElementSetAttributeValue(appElem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    usleep(80_000)

    guard let win = axElement(appElem, kAXFocusedWindowAttribute as String) else {
        print("(No focused window)")
        return
    }

    var lines: [String] = []
    var seen = Set<String>()
    func walk(_ elem: AXUIElement, depth: Int) {
        if lines.count >= maxLines || depth > maxDepth { return }
        let role = axString(elem, kAXRoleAttribute as String) ?? ""
        let title = axString(elem, kAXTitleAttribute as String) ?? ""
        let val = axString(elem, kAXValueAttribute as String) ?? ""
        let desc = axString(elem, kAXDescriptionAttribute as String) ?? ""
        let text = cleanSnippet([title, desc, val].filter { !$0.isEmpty }.joined(separator: " — "), limit: 180)
        let shortRole = role.replacingOccurrences(of: "AX", with: "")
        if !text.isEmpty && !seen.contains(text) {
            seen.insert(text)
            let indent = String(repeating: " ", count: min(depth, 10))
            lines.append("\(indent)[\(shortRole)] \(text)")
        }
        let kids = axChildren(elem)
        for child in kids.prefix(60) {
            if lines.count >= maxLines { break }
            walk(child, depth: depth + 1)
        }
    }
    walk(win, depth: 0)
    print("--- AX Outline (\(lines.count) nodes) ---")
    for l in lines { print(l) }
}

// MARK: - Image Utilities (Diff, Resize, JPEG, Contact Sheet)

func computeTinyLuma(_ image: CGImage, w: Int = 32, h: Int = 18) -> [UInt8] {
    var pixels = [UInt8](repeating: 0, count: w * h)
    let colorSpace = CGColorSpaceCreateDeviceGray()
    guard let ctx = CGContext(
        data: &pixels,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.none.rawValue
    ) else { return pixels }
    ctx.interpolationQuality = .low
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return pixels
}

func lumaMAD(_ a: [UInt8], _ b: [UInt8]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return 100.0 }
    var sum = 0
    for i in 0..<a.count {
        sum += abs(Int(a[i]) - Int(b[i]))
    }
    return Double(sum) / Double(a.count)
}

func downscaleIfNeeded(_ image: CGImage, maxWidth: Int) -> CGImage {
    let w = image.width
    let h = image.height
    guard w > maxWidth else { return image }
    let scale = Double(maxWidth) / Double(w)
    let newW = maxWidth
    let newH = max(1, Int((Double(h) * scale).rounded()))
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: newW,
        height: newH,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else { return image }
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
    return ctx.makeImage() ?? image
}

func writeJPEG(_ image: CGImage, to url: URL, quality: Double) -> Bool {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
        return false
    }
    let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
    CGImageDestinationAddImage(dest, image, opts as CFDictionary)
    return CGImageDestinationFinalize(dest)
}

func loadCGImage(at path: String) -> CGImage? {
    let url = URL(fileURLWithPath: path)
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

// MARK: - Events Storage

func loadEvents(path: String, sinceTs: Double? = nil) -> [ScreenEvent] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
    let decoder = JSONDecoder()
    var out: [ScreenEvent] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        guard let data = line.data(using: .utf8),
              let ev = try? decoder.decode(ScreenEvent.self, from: data) else { continue }
        if let s = sinceTs, ev.ts < s { continue }
        out.append(ev)
    }
    return out
}

func appendEvent(_ ev: ScreenEvent, to path: String) {
    let encoder = JSONEncoder()
    guard let data = try? encoder.encode(ev),
          var line = String(data: data, encoding: .utf8) else { return }
    line.append("\n")
    if !FileManager.default.fileExists(atPath: path) {
        FileManager.default.createFile(atPath: path, contents: Data())
    }
    if let fh = FileHandle(forWritingAtPath: path) {
        defer { try? fh.close() }
        _ = try? fh.seekToEnd()
        try? fh.write(contentsOf: Data(line.utf8))
    }
}

func appendActivityLog(_ ev: ScreenEvent, to path: String) {
    let fname = (ev.path as NSString).lastPathComponent
    let focusPart = ev.focusedText.isEmpty ? "" : "\tfocus=\(cleanSnippet(ev.focusedText, limit: 140))"
    let line = String(
        format: "%@\t%.1f\t[%@]\t%@\tframe=%@%@\n",
        formatHMS(ev.ts), ev.ts, ev.app, ev.window, fname, focusPart
    )
    if !FileManager.default.fileExists(atPath: path) {
        FileManager.default.createFile(atPath: path, contents: Data())
    }
    if let fh = FileHandle(forWritingAtPath: path) {
        defer { try? fh.close() }
        _ = try? fh.seekToEnd()
        try? fh.write(contentsOf: Data(line.utf8))
    }
}

func pruneRing(config: Config) {
    let cutoff = Date().timeIntervalSince1970 - Double(config.ringMinutes * 60)
    let fm = FileManager.default
    if let files = try? fm.contentsOfDirectory(atPath: config.ringDir) {
        for f in files where f.hasSuffix(".jpg") {
            let base = String(f.dropLast(4))
            if let ms = Int64(base), Double(ms) / 1000.0 < cutoff {
                try? fm.removeItem(atPath: (config.ringDir as NSString).appendingPathComponent(f))
            }
        }
    }
    // Compact events.jsonl periodically when > 300 KB
    let attrs = try? fm.attributesOfItem(atPath: config.eventsPath)
    if let sz = attrs?[.size] as? UInt64, sz > 300_000 {
        let kept = loadEvents(path: config.eventsPath, sinceTs: cutoff)
        let encoder = JSONEncoder()
        var buf = ""
        for e in kept {
            if let d = try? encoder.encode(e), let s = String(data: d, encoding: .utf8) {
                buf.append(s)
                buf.append("\n")
            }
        }
        try? buf.write(toFile: config.eventsPath, atomically: true, encoding: .utf8)
    }
}

// MARK: - ScreenCaptureKit Capture

func captureMainDisplayImage() async throws -> CGImage {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    guard let display = content.displays.first else {
        throw NSError(domain: "agy-screen", code: 1, userInfo: [NSLocalizedDescriptionKey: "No active display found"])
    }
    let filter = SCContentFilter(display: display, excludingWindows: [])
    let scConfig = SCStreamConfiguration()
    scConfig.width = min(display.width * 2, 2560)
    scConfig.height = min(display.height * 2, 1600)
    scConfig.showsCursor = true
    return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: scConfig)
}

// MARK: - Zero-CPU Click-Through Screen-Edge Glow Vignette (NSWindow + CALayer)

final class EdgeGlowOverlay {
    private var windows: [NSWindow] = []

    func setVisible(_ visible: Bool) {
        DispatchQueue.main.async {
            if visible {
                self.show()
            } else {
                self.hide()
            }
        }
    }

    private func buildWindows() {
        for w in windows { w.orderOut(nil) }
        windows.removeAll()

        for screen in NSScreen.screens {
            let frame = screen.frame
            let win = NSWindow(
                contentRect: frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.setFrame(frame, display: false)
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = false
            win.ignoresMouseEvents = true
            win.level = .statusBar
            win.sharingType = .none
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            win.alphaValue = 0.0

            let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
            view.wantsLayer = true
            let root = CALayer()
            root.frame = CGRect(origin: .zero, size: frame.size)
            view.layer = root

            let w = frame.width
            let h = frame.height
            let glowThick: CGFloat = 28.0
            // Calm "shield / privacy" cyan-blue vignette
            let cEdge = NSColor(calibratedRed: 0.18, green: 0.72, blue: 0.98, alpha: 0.55).cgColor
            let cMid  = NSColor(calibratedRed: 0.18, green: 0.72, blue: 0.98, alpha: 0.16).cgColor
            let cZero = NSColor(calibratedRed: 0.18, green: 0.72, blue: 0.98, alpha: 0.0).cgColor

            // Top edge (y = h - glowThick .. h in flipped=false AppKit layer coords)
            let top = CAGradientLayer()
            top.frame = CGRect(x: 0, y: h - glowThick, width: w, height: glowThick)
            top.colors = [cEdge, cMid, cZero]
            top.locations = [0.0, 0.35, 1.0]
            top.startPoint = CGPoint(x: 0.5, y: 1.0)
            top.endPoint = CGPoint(x: 0.5, y: 0.0)
            root.addSublayer(top)

            // Bottom edge
            let bottom = CAGradientLayer()
            bottom.frame = CGRect(x: 0, y: 0, width: w, height: glowThick)
            bottom.colors = [cEdge, cMid, cZero]
            bottom.locations = [0.0, 0.35, 1.0]
            bottom.startPoint = CGPoint(x: 0.5, y: 0.0)
            bottom.endPoint = CGPoint(x: 0.5, y: 1.0)
            root.addSublayer(bottom)

            // Left edge
            let left = CAGradientLayer()
            left.frame = CGRect(x: 0, y: 0, width: glowThick, height: h)
            left.colors = [cEdge, cMid, cZero]
            left.locations = [0.0, 0.35, 1.0]
            left.startPoint = CGPoint(x: 0.0, y: 0.5)
            left.endPoint = CGPoint(x: 1.0, y: 0.5)
            root.addSublayer(left)

            // Right edge
            let right = CAGradientLayer()
            right.frame = CGRect(x: w - glowThick, y: 0, width: glowThick, height: h)
            right.colors = [cEdge, cMid, cZero]
            right.locations = [0.0, 0.35, 1.0]
            right.startPoint = CGPoint(x: 1.0, y: 0.5)
            right.endPoint = CGPoint(x: 0.0, y: 0.5)
            root.addSublayer(right)

            // Subtle crisp 2px outer hairline for unmistakable peripheral cue
            let rim = CALayer()
            rim.frame = CGRect(origin: .zero, size: frame.size)
            rim.borderWidth = 2.0
            rim.borderColor = NSColor(calibratedRed: 0.32, green: 0.82, blue: 1.0, alpha: 0.65).cgColor
            root.addSublayer(rim)

            win.contentView = view
            windows.append(win)
        }
    }

    private func show() {
        buildWindows()
        for w in windows {
            w.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                w.animator().alphaValue = 1.0
            }
        }
    }

    private func hide() {
        let current = windows
        for w in current {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                w.animator().alphaValue = 0.0
            }, completionHandler: {
                w.orderOut(nil)
            })
        }
    }
}

let globalOverlay = EdgeGlowOverlay()

// MARK: - Global F5 Privacy Toggle Tap (Swallows F5 so macOS Dictation never pops up)

var globalToggleTap: CFMachPort?
var globalSilent = false
// 96 = standard F5 (or Fn+F5), 176 = Apple Silicon MacBook physical F5 (Mic/Dictation key when fnState=0)
let kToggleKeyCodes: Set<Int64> = [96, 176]

func isGlowOnActive() -> Bool {
    FileManager.default.fileExists(atPath: kInvertGlowFlagPath)
}

func syncOverlayVisibility() {
    let shouldShow = isGlowOnActive() ? !isPaused() : isPaused()
    globalOverlay.setVisible(shouldShow)
}

func togglePrivacyPause() {
    let nextPaused = !isPaused()
    setPaused(nextPaused)
    syncOverlayVisibility()
    if nextPaused {
        playSound("Basso", silent: globalSilent)
        print("⏸️  [F5] Privacy pause ON — screen capture paused")
    } else {
        playSound("Tink", silent: globalSilent)
        print("▶️  [F5] Privacy pause OFF — screen capture resumed")
    }
    fflush(stdout)
}

var globalSigUsr1Source: DispatchSourceSignal?
var globalSigUsr2Source: DispatchSourceSignal?

func installToggleSignalHandler() {
    signal(SIGUSR1, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    src.setEventHandler {
        togglePrivacyPause()
    }
    src.resume()
    globalSigUsr1Source = src

    // SIGUSR2 refreshes edge glow visibility when user flips "Glow While Recording" mode
    signal(SIGUSR2, SIG_IGN)
    let src2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
    src2.setEventHandler {
        syncOverlayVisibility()
    }
    src2.resume()
    globalSigUsr2Source = src2
}

func toggleTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = globalToggleTap { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    if type == .keyDown || type == .keyUp {
        let kc = event.getIntegerValueField(.keyboardEventKeycode)
        if kToggleKeyCodes.contains(kc) {
            if type == .keyDown {
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if !isRepeat {
                    togglePrivacyPause()
                }
            }
            // Swallow both keyDown and keyUp so macOS Dictation does not trigger
            return nil
        }
    }
    return Unmanaged.passUnretained(event)
}

func installF5ToggleTap(silent: Bool) {
    globalSilent = silent
    let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        | CGEventMask(1 << CGEventType.keyUp.rawValue)
    // Prefer active .defaultTap to swallow F5; fall back to .listenOnly if Accessibility lacks tap permission
    let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: mask,
        callback: toggleTapCallback,
        userInfo: nil
    ) ?? CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .listenOnly,
        eventsOfInterest: mask,
        callback: toggleTapCallback,
        userInfo: nil
    )
    if let tap {
        globalToggleTap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }
}

// MARK: - Ring Daemon

func runRingDaemon(config: Config) {
    try? FileManager.default.createDirectory(atPath: config.ringDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: config.outDir, withIntermediateDirectories: true)

    if let oldPid = readDaemonPid(), oldPid != getpid() {
        kill(oldPid, SIGTERM)
        usleep(150_000)
    }
    writeDaemonPid()
    setPaused(false)

    // Initialize WindowServer connection as a background accessory (no Dock icon, no focus steal)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    installF5ToggleTap(silent: config.silent)
    installToggleSignalHandler()
    syncOverlayVisibility()

    print("🖥️  agy-screen (rolling screen + AX ring buffer)")
    print("   Rate:     \(config.fps) fps (change-gated diff >= \(config.diffThreshold))")
    print("   Ring cap: \(config.ringMinutes) min in \(config.ringDir)")
    print("   Privacy:  Press [F5] anytime to pause/resume capture (cyan edge glow = paused)")
    print("   Ctrl+C to quit.\n")
    fflush(stdout)

    let intervalNs = UInt64((1.0 / max(config.fps, 0.1)) * 1_000_000_000)

    Task.detached(priority: .utility) {
        var lastLuma: [UInt8]? = nil
        var lastAppWin = ""
        var lastLoggedSig = ""
        var lastLoggedTs: Double = 0
        var ticks = 0

        while true {
            let loopStart = Date().timeIntervalSince1970
            if !isPaused() {
                do {
                    let rawImg = try await captureMainDisplayImage()
                    let scaled = downscaleIfNeeded(rawImg, maxWidth: config.maxWidth)
                    let luma = computeTinyLuma(scaled)
                    let ax = captureFrontmostAX()
                    let appWin = "\(ax.app)|\(ax.window)"
                    let diff = lastLuma.map { lumaMAD($0, luma) } ?? 100.0
                    let appChanged = appWin != lastAppWin

                    if diff >= config.diffThreshold || appChanged {
                        let ts = Date().timeIntervalSince1970
                        let ms = Int64((ts * 1000.0).rounded())
                        let path = (config.ringDir as NSString).appendingPathComponent("\(ms).jpg")
                        if writeJPEG(scaled, to: URL(fileURLWithPath: path), quality: config.jpegQuality) {
                            let ev = ScreenEvent(
                                ts: ts,
                                path: path,
                                app: ax.app,
                                bundleId: ax.bundleId,
                                window: ax.window,
                                focusedRole: ax.focusedRole,
                                focusedText: ax.focusedText,
                                diff: (diff * 10).rounded() / 10
                            )
                            appendEvent(ev, to: config.eventsPath)
                            // Write a clean, grep-friendly deduplicated line to activity.log
                            let sig = "\(ax.app)|\(ax.window)|\(ax.focusedText.prefix(60))"
                            if sig != lastLoggedSig || (ts - lastLoggedTs >= 12.0 && diff >= 8.0) {
                                appendActivityLog(ev, to: config.activityLogPath)
                                lastLoggedSig = sig
                                lastLoggedTs = ts
                            }
                            lastLuma = luma
                            lastAppWin = appWin
                        }
                    }

                    ticks += 1
                    if ticks % 15 == 0 {
                        pruneRing(config: config)
                    }
                } catch {
                    fputs("⚠️  Screen capture error (grant Screen Recording permission): \(error.localizedDescription)\n", stderr)
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            }
            let elapsedNs = UInt64(max(0, Date().timeIntervalSince1970 - loopStart) * 1_000_000_000)
            if intervalNs > elapsedNs {
                try? await Task.sleep(nanoseconds: intervalNs - elapsedNs)
            }
        }
    }

    app.run()
}

// MARK: - Query Commands (--status, --timeline, --overview, --frame)

func runStatus(config: Config) {
    if let pid = readDaemonPid() {
        let state = isPaused() ? "PAUSED (F5)" : "running"
        print("Daemon:   \(state) (pid \(pid))")
    } else {
        print("Daemon:   stopped")
    }
    let fm = FileManager.default
    let files = (try? fm.contentsOfDirectory(atPath: config.ringDir))?.filter { $0.hasSuffix(".jpg") } ?? []
    var totalBytes: UInt64 = 0
    for f in files {
        let p = (config.ringDir as NSString).appendingPathComponent(f)
        if let sz = (try? fm.attributesOfItem(atPath: p))?[.size] as? UInt64 {
            totalBytes += sz
        }
    }
    print(String(format: "Ring:     %d frames (%.1f MB)", files.count, Double(totalBytes) / (1024 * 1024)))
    let ax = captureFrontmostAX()
    print("Front:    \(ax.app) — \(ax.window)")
}

func runTimeline(config: Config) {
    let now = Date().timeIntervalSince1970
    let since = now - config.lastSeconds
    let events = loadEvents(path: config.eventsPath, sinceTs: since).filter {
        FileManager.default.fileExists(atPath: $0.path)
    }
    guard !events.isEmpty else {
        print("Screen timeline: no captured frames in last \(Int(config.lastSeconds))s.")
        return
    }

    // Group contiguous events by (app, window)
    struct Group {
        var startTs: Double
        var endTs: Double
        var app: String
        var window: String
        var focusedText: String
        var count: Int
        var maxDiff: Double
    }
    var groups: [Group] = []
    for ev in events {
        if var last = groups.last, last.app == ev.app && last.window == ev.window && (ev.ts - last.endTs) < 20.0 {
            last.endTs = ev.ts
            last.count += 1
            last.maxDiff = max(last.maxDiff, ev.diff)
            if !ev.focusedText.isEmpty { last.focusedText = ev.focusedText }
            groups[groups.count - 1] = last
        } else {
            groups.append(Group(
                startTs: ev.ts, endTs: ev.ts, app: ev.app, window: ev.window,
                focusedText: ev.focusedText, count: 1, maxDiff: ev.diff
            ))
        }
    }

    print(String(
        format: "Screen timeline: %@ -> %@ (%d frames, %d activity blocks)",
        formatHMS(events.first!.ts), formatHMS(events.last!.ts), events.count, groups.count
    ))
    for (i, g) in groups.enumerated() {
        let dur = max(1.0, g.endTs - g.startTs)
        let focus = g.focusedText.isEmpty ? "" : " | focus: \(cleanSnippet(g.focusedText, limit: 80))"
        print(String(
            format: "  #%d  %@ - %@ (%4.0fs, %2df, Δ%4.1f)  [%.1f..%.1f]  %@ — %@%@",
            i + 1, formatHMS(g.startTs), formatHMS(g.endTs), dur, g.count, g.maxDiff,
            g.startTs, g.endTs, g.app, g.window, focus
        ))
    }
}

func runFrame(config: Config) {
    let events = loadEvents(path: config.eventsPath).filter {
        FileManager.default.fileExists(atPath: $0.path)
    }
    guard !events.isEmpty else {
        fputs("❌ No captured frames available.\n", stderr)
        exit(1)
    }
    let chosen: ScreenEvent
    if let target = config.atTs {
        chosen = events.min(by: { abs($0.ts - target) < abs($1.ts - target) })!
    } else {
        chosen = events.last!
    }
    fputs("Frame @ \(formatHMS(chosen.ts)) (\(chosen.app) — \(chosen.window))\n", stderr)
    print(chosen.path)
}

func lookupAudioTimeBounds(audioPath: String) -> (Double, Double)? {
    let targetName = (audioPath as NSString).lastPathComponent
    let pttBase = FileManager.default.homeDirectoryForCurrentUser.path + "/Desktop/agy-ptt"
    let metaFiles = [pttBase + "/clips/clips-meta.jsonl", pttBase + "/inbox.jsonl"]
    for mf in metaFiles {
        guard let text = try? String(contentsOfFile: mf, encoding: .utf8) else { continue }
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let p = obj["path"] as? String else { continue }
            if p == audioPath || (p as NSString).lastPathComponent == targetName {
                let ts = obj["ts"] as? Double ?? 0
                let dur = obj["duration"] as? Double ?? 0
                let s = obj["start_ts"] as? Double ?? (ts - dur)
                let e = obj["end_ts"] as? Double ?? ts
                if e > s { return (s, e) }
            }
        }
    }
    return nil
}

func findFFmpeg() -> String? {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let candidates = [
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg",
        home + "/opt/miniconda3/bin/ffmpeg",
        home + "/.local/bin/ffmpeg",
    ]
    for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
        return c
    }
    return nil
}

func runSyncVideo(config: Config) {
    guard !config.audioPath.isEmpty, FileManager.default.fileExists(atPath: config.audioPath) else {
        fputs("❌ --sync-video requires an existing --audio <path.m4a>\n", stderr)
        exit(1)
    }
    guard let ffmpeg = findFFmpeg() else {
        fputs("❌ ffmpeg not found.\n", stderr)
        exit(1)
    }

    var fromTs = config.fromTs
    var toTs = config.toTs
    if fromTs == nil || toTs == nil {
        if let (s, e) = lookupAudioTimeBounds(audioPath: config.audioPath) {
            fromTs = fromTs ?? s
            toTs = toTs ?? e
        }
    }
    guard let startTs = fromTs, let endTs = toTs, endTs > startTs else {
        fputs("❌ Could not resolve [start_ts, end_ts] for \(config.audioPath). Pass --from and --to explicitly.\n", stderr)
        exit(1)
    }

    let allEvents = loadEvents(path: config.eventsPath).filter {
        FileManager.default.fileExists(atPath: $0.path)
    }
    guard !allEvents.isEmpty else {
        fputs("❌ No captured screen frames available.\n", stderr)
        exit(1)
    }

    // Grab the frame active right at startTs (latest frame <= startTs), plus all frames inside (startTs, endTs]
    var timelineFrames: [(path: String, ts: Double)] = []
    if let anchor = allEvents.last(where: { $0.ts <= startTs }) {
        timelineFrames.append((anchor.path, startTs))
    }
    for ev in allEvents where ev.ts > startTs && ev.ts <= endTs {
        timelineFrames.append((ev.path, ev.ts))
    }
    if timelineFrames.isEmpty {
        // Fallback to closest frame to midpoint
        let mid = (startTs + endTs) / 2.0
        let closest = allEvents.min(by: { abs($0.ts - mid) < abs($1.ts - mid) })!
        timelineFrames.append((closest.path, startTs))
    }

    // Build ffmpeg concat list with exact inter-frame durations aligned to wall-clock audio
    var concatLines = ""
    for idx in 0..<timelineFrames.count {
        let cur = timelineFrames[idx]
        let nextTs = (idx + 1 < timelineFrames.count) ? timelineFrames[idx + 1].ts : endTs
        let dur = max(0.1, nextTs - cur.ts)
        let escaped = cur.path.replacingOccurrences(of: "'", with: "'\\''")
        concatLines += "file '\(escaped)'\n"
        concatLines += String(format: "duration %.3f\n", dur)
    }
    // Repeat final frame per ffmpeg concat demuxer requirement
    let lastEscaped = timelineFrames.last!.path.replacingOccurrences(of: "'", with: "'\\''")
    concatLines += "file '\(lastEscaped)'\n"

    try? FileManager.default.createDirectory(atPath: config.outDir, withIntermediateDirectories: true)
    let listPath = "/tmp/agy-screen-concat-\(getpid()).txt"
    try? concatLines.write(toFile: listPath, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(atPath: listPath) }

    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "yyyyMMdd-HHmmss"
    let outPath = (config.outDir as NSString).appendingPathComponent("sync-\(df.string(from: Date(timeIntervalSince1970: startTs))).mp4")

    let totalDur = max(0.5, endTs - startTs)
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: ffmpeg)
    proc.standardInput = FileHandle.nullDevice
    proc.arguments = [
        "-nostdin", "-y", "-loglevel", "error",
        "-f", "concat", "-safe", "0", "-i", listPath,
        "-i", config.audioPath,
        "-vf", "fps=2,scale=1280:-2",
        "-c:v", "libx264", "-preset", "ultrafast", "-crf", "28",
        "-pix_fmt", "yuv420p",
        "-c:a", "copy",
        "-t", String(format: "%.2f", totalDur),
        "-movflags", "+faststart",
        outPath,
    ]
    do {
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            fputs("❌ ffmpeg exited with status \(proc.terminationStatus)\n", stderr)
            exit(1)
        }
        fputs(String(format: "Synced %d frames + audio (%.1fs, %@..%@)\n",
                     timelineFrames.count, endTs - startTs, formatHMS(startTs), formatHMS(endTs)), stderr)
        print(outPath)
    } catch {
        fputs("❌ Failed to run ffmpeg: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

func runOverview(config: Config) {
    let now = Date().timeIntervalSince1970
    let since = now - config.lastSeconds
    let events = loadEvents(path: config.eventsPath, sinceTs: since).filter {
        FileManager.default.fileExists(atPath: $0.path)
    }
    guard !events.isEmpty else {
        fputs("❌ No frames in last \(Int(config.lastSeconds))s to build overview.\n", stderr)
        exit(1)
    }

    let maxTiles = max(1, config.cols * config.rows)
    // Pick representative keyframes evenly across time, preferring high-diff moments in each bucket
    var selected: [ScreenEvent] = []
    if events.count <= maxTiles {
        selected = events
    } else {
        let bucketSize = Double(events.count) / Double(maxTiles)
        for b in 0..<maxTiles {
            let lo = Int(Double(b) * bucketSize)
            let hi = min(events.count, max(lo + 1, Int(Double(b + 1) * bucketSize)))
            let slice = events[lo..<hi]
            if b == maxTiles - 1 {
                selected.append(events.last!)
            } else if let best = slice.max(by: { $0.diff < $1.diff }) {
                selected.append(best)
            }
        }
    }

    let cols = min(config.cols, selected.count)
    let rows = (selected.count + cols - 1) / cols
    let pad = cols >= 6 ? 6 : 12
    // Auto-scale tile size to keep total canvas width <= ~1720px even for 36-60 tile dense mosaics!
    let targetMaxW = 1720
    let tileW = min(420, max(160, (targetMaxW - pad * (cols + 1)) / max(1, cols)))
    let tileH = max(100, Int((Double(tileW) * 0.625).rounded()))
    let compact = cols >= 6
    let headerH = compact ? 18 : 34
    let canvasW = pad + cols * (tileW + pad)
    let canvasH = pad + rows * (tileH + headerH + pad)

    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: canvasW,
        pixelsHigh: canvasH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // Dark slate background
    NSColor(calibratedRed: 0.06, green: 0.07, blue: 0.09, alpha: 1.0).setFill()
    NSRect(x: 0, y: 0, width: canvasW, height: canvasH).fill()

    let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: compact ? 9.5 : 11.5, weight: .semibold),
        .foregroundColor: NSColor(calibratedRed: 0.93, green: 0.95, blue: 0.98, alpha: 1.0),
    ]
    let subAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 10.5, weight: .regular),
        .foregroundColor: NSColor(calibratedRed: 0.62, green: 0.70, blue: 0.80, alpha: 1.0),
    ]

    for (idx, ev) in selected.enumerated() {
        let col = idx % cols
        let row = idx / cols
        let x = pad + col * (tileW + pad)
        // Flip Y so row 0 is at the top
        let cellTop = canvasH - pad - row * (tileH + headerH + pad)
        let imgY = cellTop - headerH - tileH

        // Header bar
        let headerRect = NSRect(x: x, y: cellTop - headerH, width: tileW, height: headerH)
        NSColor(calibratedRed: 0.12, green: 0.14, blue: 0.19, alpha: 1.0).setFill()
        headerRect.fill()

        if compact {
            let headerStr = "F\(idx + 1) \(formatHMS(ev.ts)) \(cleanSnippet(ev.app, limit: 14))"
            (headerStr as NSString).draw(at: NSPoint(x: x + 4, y: cellTop - 14), withAttributes: titleAttrs)
        } else {
            let headerStr = "[F\(idx + 1) \(formatHMS(ev.ts))] \(ev.app)"
            (headerStr as NSString).draw(at: NSPoint(x: x + 6, y: cellTop - 16), withAttributes: titleAttrs)
            let winStr = cleanSnippet(ev.window, limit: 48)
            (winStr as NSString).draw(at: NSPoint(x: x + 6, y: cellTop - 31), withAttributes: subAttrs)
        }

        // Draw screenshot preserving aspect ratio inside tile
        let tileRect = NSRect(x: x, y: imgY, width: tileW, height: tileH)
        NSColor(calibratedRed: 0.02, green: 0.02, blue: 0.03, alpha: 1.0).setFill()
        tileRect.fill()

        if let cgImg = loadCGImage(at: ev.path) {
            let nsImg = NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
            let imgAspect = Double(cgImg.width) / max(1.0, Double(cgImg.height))
            let boxAspect = Double(tileW) / Double(tileH)
            var drawRect = tileRect
            if imgAspect > boxAspect {
                let h = Double(tileW) / imgAspect
                drawRect = NSRect(x: Double(x), y: Double(imgY) + (Double(tileH) - h) / 2.0, width: Double(tileW), height: h)
            } else {
                let w = Double(tileH) * imgAspect
                drawRect = NSRect(x: Double(x) + (Double(tileW) - w) / 2.0, y: Double(imgY), width: w, height: Double(tileH))
            }
            nsImg.draw(in: drawRect)
        }

        // Crisp subtle border
        NSColor(calibratedRed: 0.25, green: 0.30, blue: 0.40, alpha: 0.8).setStroke()
        let border = NSBezierPath(rect: NSRect(x: x, y: imgY, width: tileW, height: tileH + headerH))
        border.lineWidth = 1.0
        border.stroke()
    }

    NSGraphicsContext.restoreGraphicsState()

    try? FileManager.default.createDirectory(atPath: config.outDir, withIntermediateDirectories: true)
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "yyyyMMdd-HHmmss"
    let outPath = (config.outDir as NSString).appendingPathComponent("overview-\(df.string(from: Date())).png")
    if let pngData = rep.representation(using: .png, properties: [:]) {
        try? pngData.write(to: URL(fileURLWithPath: outPath))
        for (idx, ev) in selected.enumerated() {
            fputs(String(format: "[F%d] %@ (ts=%.1f) %@ — %@ -> %@\n", idx + 1, formatHMS(ev.ts), ev.ts, ev.app, ev.window, ev.path), stderr)
        }
        print(outPath)
    } else {
        fputs("❌ Failed to encode overview PNG.\n", stderr)
        exit(1)
    }
}

// MARK: - CLI Parsing

func printHelp() {
    print("""
    agy-screen — Zero-ML Rolling Screen + AX Ring Buffer for Antigravity

    Usage:
      agy-screen --ring [options]         Start continuous change-gated screen + AX ring daemon (F5 toggles privacy pause)
      agy-screen --status                 Show daemon status, ring stats, and current frontmost app/window
      agy-screen --timeline [--last 180]  Print compact grouped activity timeline with AX focus metadata
      agy-screen --overview [--last 180]  Render a visual contact-sheet PNG (default 4x2 keyframes) and print its path
      agy-screen --frame [--at <ts>]      Print path to exact JPEG frame closest to <ts> (or latest)
      agy-screen --sync-video --audio <m4a> [--from <ts> --to <ts>]
                                          Lazily mux wall-clock aligned screen frames + audio into a tiny .mp4
      agy-screen --ax                     Dump compact Accessibility outline of current frontmost window
      agy-screen --stop-daemon            Stop the running --ring daemon

    Options:
      --fps <N>            Polling rate in fps (default: 0.5 = every 2s)
      --ring-minutes <N>   Max ring buffer length in minutes (default: 10)
      --last <sec>         Window in seconds for --timeline / --overview (default: 180)
      --at <ts>            Unix timestamp for --frame
      --cols <N> --rows <N> Contact-sheet grid size for --overview (default: 4x2)
      --silent             Disable F5 pause/resume feedback sounds
    """)
}

var cfg = Config()
let args = Array(CommandLine.arguments.dropFirst())
var i = 0
while i < args.count {
    let a = args[i]
    switch a {
    case "--ring": cfg.mode = .ring
    case "--status": cfg.mode = .status
    case "--timeline": cfg.mode = .timeline
    case "--overview": cfg.mode = .overview
    case "--frame": cfg.mode = .frame
    case "--sync-video": cfg.mode = .syncVideo
    case "--ax": cfg.mode = .ax
    case "--stop-daemon": cfg.mode = .stopDaemon
    case "--silent": cfg.silent = true
    case "--audio":
        i += 1; if i < args.count { cfg.audioPath = args[i] }
    case "--from":
        i += 1; if i < args.count, let v = Double(args[i]) { cfg.fromTs = v }
    case "--to":
        i += 1; if i < args.count, let v = Double(args[i]) { cfg.toTs = v }
    case "--fps":
        i += 1; if i < args.count, let v = Double(args[i]) { cfg.fps = v }
    case "--ring-minutes":
        i += 1; if i < args.count, let v = Int(args[i]) { cfg.ringMinutes = max(1, v) }
    case "--last":
        i += 1; if i < args.count, let v = Double(args[i]) { cfg.lastSeconds = max(5, v) }
    case "--at":
        i += 1; if i < args.count, let v = Double(args[i]) { cfg.atTs = v }
    case "--cols":
        i += 1; if i < args.count, let v = Int(args[i]) { cfg.cols = max(1, v) }
    case "--rows":
        i += 1; if i < args.count, let v = Int(args[i]) { cfg.rows = max(1, v) }
    case "-h", "--help":
        printHelp(); exit(0)
    default:
        fputs("Unknown option: \(a)\n", stderr); exit(1)
    }
    i += 1
}
cfg.finalizePaths()

switch cfg.mode {
case .ring:
    runRingDaemon(config: cfg)
case .status:
    runStatus(config: cfg)
case .timeline:
    runTimeline(config: cfg)
case .overview:
    runOverview(config: cfg)
case .frame:
    runFrame(config: cfg)
case .syncVideo:
    runSyncVideo(config: cfg)
case .ax:
    dumpAXTree()
case .stopDaemon:
    if let pid = readDaemonPid() {
        kill(pid, SIGTERM)
        try? FileManager.default.removeItem(atPath: kDaemonPidPath)
        print("Stopped agy-screen daemon (pid \(pid)).")
    } else {
        print("No running agy-screen daemon.")
    }
}
