import AVFoundation
import AppKit
import ApplicationServices
import CoreAudio
import CoreGraphics
import CoreMedia
import CoreVideo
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

func defaultSenseRootDir() -> String {
    if let env = ProcessInfo.processInfo.environment["AGY_SENSE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !env.isEmpty {
        return (env as NSString).expandingTildeInPath
    }
    return FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Application Support/AgySense"
}

func excludeFromBackup(path: String) {
    var url = URL(fileURLWithPath: path)
    var rv = URLResourceValues()
    rv.isExcludedFromBackup = true
    try? url.setResourceValues(rv)
}

struct Config {
    var mode: Mode = .ring
    var baseDir: String = defaultSenseRootDir() + "/screen"
    var ringDir: String = ""
    var eventsPath: String = ""
    var activityLogPath: String = ""
    var outDir: String = ""
    var fps: Double = 1.0
    var chunkSeconds: Double = 60.0
    var ringMinutes: Int = 180
    var maxDiskMB: Int = 500
    var maxWidth: Int = 1440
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
let kInvertGlowFlagPath = "/tmp/agy-screen-glow-on-paused"
let kSystemAudioOffFlagPath = "/tmp/agy-system-audio-off"

struct ScreenEvent: Codable {
    let ts: Double
    let path: String          // .mp4 chunk path (or legacy .jpg)
    let offset: Double?       // PTS offset in seconds inside .mp4 chunk
    let app: String
    let bundleId: String
    let window: String
    let focusedRole: String
    let focusedText: String
    let diff: Double
    let trigger: String?      // "poll", "click", "app"
    let clickX: Int?
    let clickY: Int?
    let clickTarget: String?
    let selectedText: String?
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

func isGlowOnPaused() -> Bool {
    FileManager.default.fileExists(atPath: kInvertGlowFlagPath)
}

func isSystemAudioDisabled() -> Bool {
    FileManager.default.fileExists(atPath: kSystemAudioOffFlagPath)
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
        if focusedRole != "AXSecureTextField" {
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
    }

    return AXSnapshot(
        app: appName,
        bundleId: bundleId,
        window: cleanSnippet(winTitle, limit: 160),
        focusedRole: focusedRole,
        focusedText: focusedText
    )
}

func isSensitiveContext(ax: AXSnapshot) -> Bool {
    if ax.focusedRole == "AXSecureTextField" {
        return true
    }
    let bid = ax.bundleId.lowercased()
    let app = ax.app.lowercased()
    let sensitiveBundleTerms = [
        "com.1password",
        "com.agilebits",
        "com.apple.passwords",
        "com.apple.keychainaccess",
        "com.apple.securityagent",
        "bitwarden",
        "keepassxc",
        "dashlane",
        "lastpass",
    ]
    for term in sensitiveBundleTerms {
        if bid.contains(term) { return true }
    }
    if app == "passwords" || app == "密码" {
        return true
    }
    let sensitiveAppTerms = [
        "1password",
        "keychain access",
        "bitwarden",
        "keepassxc",
        "dashlane",
        "lastpass",
        "securityagent",
    ]
    for term in sensitiveAppTerms {
        if app.contains(term) { return true }
    }
    let win = ax.window.lowercased()
    let privateMarkers = [
        "incognito",
        "inprivate",
        "private browsing",
        "— private",
        "- private",
        "无痕",
        "隐私浏览",
    ]
    for marker in privateMarkers {
        if win.contains(marker) { return true }
    }
    return false
}

struct ClickBreadcrumb {
    let clickTarget: String?
    let selectedText: String?
    let isSecureHit: Bool
}

func captureClickBreadcrumb(x: Double, y: Double) -> ClickBreadcrumb {
    guard AXIsProcessTrusted() else {
        return ClickBreadcrumb(clickTarget: nil, selectedText: nil, isSecureHit: false)
    }

    var clickTarget: String? = nil
    var isSecureHit = false
    var hitElem: AXUIElement?
    let sysWide = AXUIElementCreateSystemWide()
    if AXUIElementCopyElementAtPosition(sysWide, Float(x), Float(y), &hitElem) == .success,
       let elem = hitElem {
        let role = axString(elem, kAXRoleAttribute as String) ?? ""
        if role == "AXSecureTextField" {
            isSecureHit = true
        } else {
            let shortRole = role.replacingOccurrences(of: "AX", with: "")
            let rawParts = [
                axString(elem, kAXTitleAttribute as String),
                axString(elem, kAXDescriptionAttribute as String),
                axString(elem, kAXValueAttribute as String),
            ].compactMap { $0 }.map { cleanSnippet($0, limit: 100) }.filter { !$0.isEmpty }

            var deduped: [String] = []
            for p in rawParts {
                if !deduped.contains(p) { deduped.append(p) }
            }
            let body = cleanSnippet(deduped.joined(separator: " | "), limit: 120)
            if !shortRole.isEmpty && !body.isEmpty {
                clickTarget = "[\(shortRole)] \(body)"
            } else if !body.isEmpty {
                clickTarget = body
            } else if !shortRole.isEmpty {
                clickTarget = "[\(shortRole)]"
            }
        }
    }

    if isSecureHit {
        return ClickBreadcrumb(clickTarget: nil, selectedText: nil, isSecureHit: true)
    }

    var selectedText: String? = nil
    var pid: pid_t = 0
    let getPid = {
        if let app = NSWorkspace.shared.frontmostApplication {
            pid = app.processIdentifier
        }
    }
    if Thread.isMainThread { getPid() } else { DispatchQueue.main.sync(execute: getPid) }

    if pid > 0 {
        let appElem = AXUIElementCreateApplication(pid)
        if let focused = axElement(appElem, kAXFocusedUIElementAttribute as String) {
            let role = axString(focused, kAXRoleAttribute as String) ?? ""
            if role == "AXSecureTextField" {
                return ClickBreadcrumb(clickTarget: nil, selectedText: nil, isSecureHit: true)
            }
            if let sel = axString(focused, kAXSelectedTextAttribute as String) {
                let cleaned = cleanSnippet(sel, limit: 160)
                if !cleaned.isEmpty {
                    selectedText = cleaned
                }
            }
        }
    }

    return ClickBreadcrumb(clickTarget: clickTarget, selectedText: selectedText, isSecureHit: false)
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
        if role == "AXSecureTextField" { return }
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

// MARK: - Image Utilities (Diff, Even-Sized Scale, JPEG, PixelBuffer)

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

func downscaleEven(_ image: CGImage, maxWidth: Int) -> CGImage {
    let w = image.width
    let h = image.height
    let scale = w > maxWidth ? Double(maxWidth) / Double(w) : 1.0
    // Video codecs require even width & height
    let newW = max(2, (Int((Double(w) * scale).rounded()) / 2) * 2)
    let newH = max(2, (Int((Double(h) * scale).rounded()) / 2) * 2)
    if newW == w && newH == h { return image }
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

func writeJPEG(_ image: CGImage, to url: URL, quality: Double = 0.78) -> Bool {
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

// MARK: - Hardware HEVC Fragmented MP4 Chunk Writer (Apple Silicon Media Engine)

final class HEVCChunkWriter {
    let path: String
    let startTs: Double
    let width: Int
    let height: Int
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var lastPts: Double = -1.0
    private(set) var frameCount: Int = 0
    private var finished = false

    init(path: String, startTs: Double, width: Int, height: Int) throws {
        self.path = path
        self.startTs = startTs
        self.width = width
        self.height = height

        let url = URL(fileURLWithPath: path)
        try? FileManager.default.removeItem(at: url)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // Fragmented MP4: flush playable moof fragments every 5s so open chunks are readable & crash-safe
        writer.movieFragmentInterval = CMTime(seconds: 5.0, preferredTimescale: 600)
        writer.shouldOptimizeForNetworkUse = false

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 1_200_000,
                AVVideoMaxKeyFrameIntervalKey: 15,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = true

        let pbAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: pbAttrs
        )
        guard writer.canAdd(input) else {
            throw NSError(domain: "agy-screen", code: 10, userInfo: [NSLocalizedDescriptionKey: "Cannot add HEVC video input"])
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "agy-screen", code: 11, userInfo: [NSLocalizedDescriptionKey: "Failed to start AVAssetWriter"])
        }
        writer.startSession(atSourceTime: .zero)

        self.writer = writer
        self.input = input
        self.adaptor = adaptor
    }

    func append(image: CGImage, atTs ts: Double) -> Double? {
        guard !finished, writer.status == .writing else { return nil }
        // Wait briefly if encoder backpressured
        var spins = 0
        while !input.isReadyForMoreMediaData && spins < 50 {
            usleep(5_000)
            spins += 1
        }
        guard input.isReadyForMoreMediaData else { return nil }

        guard let pool = adaptor.pixelBufferPool else { return nil }
        var pbOpt: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOpt) == kCVReturnSuccess,
              let pb = pbOpt else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var ptsSec = max(0.0, ts - startTs)
        if ptsSec <= lastPts {
            ptsSec = lastPts + 0.05
        }
        let pts = CMTime(seconds: ptsSec, preferredTimescale: 600)
        if adaptor.append(pb, withPresentationTime: pts) {
            lastPts = ptsSec
            frameCount += 1
            return ptsSec
        }
        return nil
    }

    func finishSync() {
        guard !finished else { return }
        finished = true
        guard writer.status == .writing else { return }
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting {
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5.0)
    }
}

// MARK: - Hardware Frame Extractor (from HEVC .mp4 chunks or latest.jpg)

final class FrameExtractorCache {
    private var generators: [String: AVAssetImageGenerator] = [:]
    private let latestPath: String

    init(ringDir: String) {
        self.latestPath = (ringDir as NSString).appendingPathComponent("latest.jpg")
    }

    private func generator(for mp4Path: String) -> AVAssetImageGenerator {
        if let g = generators[mp4Path] { return g }
        let asset = AVURLAsset(url: URL(fileURLWithPath: mp4Path))
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.6, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.6, preferredTimescale: 600)
        generators[mp4Path] = gen
        return gen
    }

    func extract(event: ScreenEvent) -> CGImage? {
        // Legacy standalone .jpg support
        if event.path.hasSuffix(".jpg") {
            return loadCGImage(at: event.path)
        }
        // Try hardware HEVC extraction from .mp4 chunk
        if FileManager.default.fileExists(atPath: event.path) {
            let gen = generator(for: event.path)
            let t = CMTime(seconds: max(0.0, event.offset ?? 0.0), preferredTimescale: 600)
            if let cg = try? gen.copyCGImage(at: t, actualTime: nil) {
                return cg
            }
        }
        // Fallback for very recent frames inside an open chunk whose first fMP4 fragment hasn't flushed yet
        if abs(Date().timeIntervalSince1970 - event.ts) < 15.0,
           FileManager.default.fileExists(atPath: latestPath) {
            return loadCGImage(at: latestPath)
        }
        return nil
    }
}

// MARK: - Events & Activity Log Storage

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
    let loc = ev.offset.map { String(format: "%@@%.1fs", fname, $0) } ?? fname
    let focusPart = ev.focusedText.isEmpty ? "" : "\tfocus=\(cleanSnippet(ev.focusedText, limit: 140))"
    var clickPart = ""
    if let cx = ev.clickX, let cy = ev.clickY {
        if let ct = ev.clickTarget, !ct.isEmpty {
            clickPart += "\tclick=(\(cx),\(cy)) \(cleanSnippet(ct, limit: 120))"
        } else if let sel = ev.selectedText, !sel.isEmpty {
            clickPart += "\tclick=(\(cx),\(cy))"
            _ = sel
        }
    }
    if let sel = ev.selectedText, !sel.isEmpty {
        clickPart += "\tsel=\"\(cleanSnippet(sel, limit: 140))\""
    }
    let line = String(
        format: "%@\t%.1f\t[%@]\t%@\tchunk=%@%@%@\n",
        formatHMS(ev.ts), ev.ts, ev.app, ev.window, loc, focusPart, clickPart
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

func pruneRing(config: Config, activeChunkPath: String?) {
    let cutoff = Date().timeIntervalSince1970 - Double(config.ringMinutes * 60)
    let fm = FileManager.default
    var keptFiles: [(path: String, ts: Double, size: UInt64)] = []
    if let files = try? fm.contentsOfDirectory(atPath: config.ringDir) {
        for f in files where f.hasSuffix(".mp4") || f.hasSuffix(".jpg") {
            if f == "latest.jpg" { continue }
            let full = (config.ringDir as NSString).appendingPathComponent(f)
            if let active = activeChunkPath, full == active { continue }
            let extLen = f.hasSuffix(".mp4") ? 4 : 4
            let base = String(f.dropLast(extLen))
            if let ms = Int64(base) {
                let ts = Double(ms) / 1000.0
                if ts < cutoff {
                    try? fm.removeItem(atPath: full)
                } else {
                    let sz = ((try? fm.attributesOfItem(atPath: full))?[.size] as? UInt64) ?? 0
                    keptFiles.append((full, ts, sz))
                }
            }
        }
    }
    // Enforce safety disk cap (default 500 MB) by pruning oldest chunks first
    let maxBytes = UInt64(max(50, config.maxDiskMB)) * 1024 * 1024
    var totalBytes = keptFiles.reduce(UInt64(0)) { $0 + $1.size }
    if totalBytes > maxBytes {
        for item in keptFiles.sorted(by: { $0.ts < $1.ts }) {
            if totalBytes <= maxBytes { break }
            try? fm.removeItem(atPath: item.path)
            totalBytes = totalBytes > item.size ? (totalBytes - item.size) : 0
        }
    }

    // Compact events.jsonl periodically when > 600 KB
    let attrs = try? fm.attributesOfItem(atPath: config.eventsPath)
    if let sz = attrs?[.size] as? UInt64, sz > 600_000 {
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

// MARK: - ScreenCaptureKit Capture (Multi-Display Active Screen)

func activeDisplayID() -> CGDirectDisplayID? {
    var result: CGDirectDisplayID? = nil
    let lookup = {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
        if let num = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            result = CGDirectDisplayID(num.uint32Value)
        }
    }
    if Thread.isMainThread {
        lookup()
    } else {
        DispatchQueue.main.sync(execute: lookup)
    }
    return result
}

func captureActiveDisplayImage() async throws -> CGImage {
    let targetID = activeDisplayID()
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    let display: SCDisplay?
    if let tid = targetID {
        display = content.displays.first(where: { $0.displayID == tid }) ?? content.displays.first
    } else {
        display = content.displays.first
    }
    guard let display else {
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
    private var isVisible = false

    func setVisible(_ visible: Bool) {
        DispatchQueue.main.async {
            if visible == self.isVisible { return }
            self.isVisible = visible
            if visible { self.show() } else { self.hide() }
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
            let cEdge = NSColor(calibratedRed: 0.18, green: 0.72, blue: 0.98, alpha: 0.55).cgColor
            let cMid  = NSColor(calibratedRed: 0.18, green: 0.72, blue: 0.98, alpha: 0.16).cgColor
            let cZero = NSColor(calibratedRed: 0.18, green: 0.72, blue: 0.98, alpha: 0.0).cgColor

            let top = CAGradientLayer()
            top.frame = CGRect(x: 0, y: h - glowThick, width: w, height: glowThick)
            top.colors = [cEdge, cMid, cZero]
            top.locations = [0.0, 0.35, 1.0]
            top.startPoint = CGPoint(x: 0.5, y: 1.0)
            top.endPoint = CGPoint(x: 0.5, y: 0.0)
            root.addSublayer(top)

            let bottom = CAGradientLayer()
            bottom.frame = CGRect(x: 0, y: 0, width: w, height: glowThick)
            bottom.colors = [cEdge, cMid, cZero]
            bottom.locations = [0.0, 0.35, 1.0]
            bottom.startPoint = CGPoint(x: 0.5, y: 0.0)
            bottom.endPoint = CGPoint(x: 0.5, y: 1.0)
            root.addSublayer(bottom)

            let left = CAGradientLayer()
            left.frame = CGRect(x: 0, y: 0, width: glowThick, height: h)
            left.colors = [cEdge, cMid, cZero]
            left.locations = [0.0, 0.35, 1.0]
            left.startPoint = CGPoint(x: 0.0, y: 0.5)
            left.endPoint = CGPoint(x: 1.0, y: 0.5)
            root.addSublayer(left)

            let right = CAGradientLayer()
            right.frame = CGRect(x: w - glowThick, y: 0, width: glowThick, height: h)
            right.colors = [cEdge, cMid, cZero]
            right.locations = [0.0, 0.35, 1.0]
            right.startPoint = CGPoint(x: 1.0, y: 0.5)
            right.endPoint = CGPoint(x: 0.0, y: 0.5)
            root.addSublayer(right)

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

// MARK: - System Audio Ring Buffer via CoreAudio Process Tap (macOS 14.2+, Zero Screen Recording Pill)

final class SystemAudioRingCapture: @unchecked Sendable {
    private let sampleRate: Double = 16_000
    private let chunkSeconds: Double = 10.0
    private var samplesPerChunk: Int { Int(sampleRate * chunkSeconds) }

    let ringDir: String
    let ringMinutes: Int

    private let lifecycleQueue = DispatchQueue(label: "agy-screen.sysaudio-lifecycle", qos: .utility)
    private let ioQueue = DispatchQueue(label: "agy-screen.sysaudio-io", qos: .userInitiated)
    private let writeQueue = DispatchQueue(label: "agy-screen.sysaudio-writer", qos: .utility)

    // Owned exclusively by lifecycleQueue
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var isRunning = false
    private var hasFailedSinceLastDisable = false
    private var hasLoggedFailure = false

    // Owned exclusively by ioQueue (reset only while IOProc is stopped)
    private var resamplePhase: Double = 0.0
    private var prevInputSample: Float = 0.0
    private var hasPrevSample: Bool = false

    // Owned exclusively by writeQueue
    private var currentHandle: FileHandle?
    private var currentChunkSamples: Int = 0

    init(ringDir: String, ringMinutes: Int = 10) {
        self.ringDir = ringDir
        self.ringMinutes = ringMinutes
        try? FileManager.default.createDirectory(atPath: ringDir, withIntermediateDirectories: true)
        excludeFromBackup(path: ringDir)
    }

    func shouldCaptureNow() -> Bool {
        !isPaused() && !isSystemSuspended() && !isSystemAudioDisabled()
    }

    func syncState() {
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            if self.shouldCaptureNow() {
                self.startIfNeededLocked()
            } else {
                self.stopLocked()
                // Allow a fresh single attempt if the user later re-enables / unpauses / wakes
                self.hasFailedSinceLastDisable = false
            }
        }
    }

    func stopSync() {
        let sem = DispatchSemaphore(value: 0)
        lifecycleQueue.async { [weak self] in
            self?.stopLocked()
            self?.writeQueue.sync {
                try? self?.currentHandle?.close()
                self?.currentHandle = nil
                self?.currentChunkSamples = 0
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 1.5)
    }

    private func logFailureOnce(_ message: String) {
        if !hasLoggedFailure {
            hasLoggedFailure = true
            fputs("⚠️  \(message)\n", stderr)
            fflush(stderr)
        }
    }

    private func ownProcessAudioObjectID() -> AudioObjectID? {
        var pid = getpid()
        var addr = AudioObjectPropertyAddress(
            mSelector: AudioObjectPropertySelector(kAudioHardwarePropertyTranslatePIDToProcessObject),
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var objID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &size,
            &objID
        )
        if status == noErr && objID != AudioObjectID(kAudioObjectUnknown) {
            return objID
        }
        return nil
    }

    private func startIfNeededLocked() {
        guard !isRunning, !hasFailedSinceLastDisable, shouldCaptureNow() else { return }
        guard #available(macOS 14.2, *) else {
            hasFailedSinceLastDisable = true
            logFailureOnce("System audio Process Tap requires macOS 14.2+ (screen ring continues)")
            return
        }
        startProcessTapLocked()
    }

    @available(macOS 14.2, *)
    private func startProcessTapLocked() {
        let exclude: [AudioObjectID] = ownProcessAudioObjectID().map { [$0] } ?? []
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: exclude)
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted
        tapDesc.name = "AgySenseSystemAudioTap"

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &createdTapID)
        guard tapStatus == noErr, createdTapID != AudioObjectID(kAudioObjectUnknown) else {
            hasFailedSinceLastDisable = true
            logFailureOnce("AudioHardwareCreateProcessTap failed (OSStatus \(tapStatus)) — grant System Audio Recording permission or check audio hardware (screen ring continues)")
            return
        }

        // Query kAudioTapPropertyUID
        var uidRef: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: AudioObjectPropertySelector(kAudioTapPropertyUID),
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let uidStatus = AudioObjectGetPropertyData(createdTapID, &uidAddr, 0, nil, &uidSize, &uidRef)
        guard uidStatus == noErr, let tapUID = uidRef?.takeRetainedValue() as String?, !tapUID.isEmpty else {
            _ = AudioHardwareDestroyProcessTap(createdTapID)
            hasFailedSinceLastDisable = true
            logFailureOnce("Failed to read kAudioTapPropertyUID (OSStatus \(uidStatus)) (screen ring continues)")
            return
        }

        // Query kAudioTapPropertyFormat
        var tapASBD = AudioStreamBasicDescription()
        var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: AudioObjectPropertySelector(kAudioTapPropertyFormat),
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(createdTapID, &fmtAddr, 0, nil, &fmtSize, &tapASBD)
        guard fmtStatus == noErr else {
            _ = AudioHardwareDestroyProcessTap(createdTapID)
            hasFailedSinceLastDisable = true
            logFailureOnce("Failed to read kAudioTapPropertyFormat (OSStatus \(fmtStatus)) (screen ring continues)")
            return
        }

        // Create private aggregate device attached to the tap
        let aggUID = "dev.rin.agy-sense.systap.\(UUID().uuidString)"
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AgySenseSystemAudioTapDevice",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]
        var createdAggID = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAggID)
        guard aggStatus == noErr, createdAggID != AudioObjectID(kAudioObjectUnknown) else {
            _ = AudioHardwareDestroyProcessTap(createdTapID)
            hasFailedSinceLastDisable = true
            logFailureOnce("AudioHardwareCreateAggregateDevice failed (OSStatus \(aggStatus)) (screen ring continues)")
            return
        }

        // Reset resampler state before registering IOProc
        ioQueue.sync {
            self.resamplePhase = 0.0
            self.prevInputSample = 0.0
            self.hasPrevSample = false
        }

        let capturedASBD = tapASBD
        var createdIOProcID: AudioDeviceIOProcID?
        let ioCreateStatus = AudioDeviceCreateIOProcIDWithBlock(&createdIOProcID, createdAggID, ioQueue) {
            [weak self] _, inInputData, _, _, _ in
            self?.handleIOInput(inInputData: inInputData, asbd: capturedASBD)
        }
        guard ioCreateStatus == noErr, let procID = createdIOProcID else {
            _ = AudioHardwareDestroyAggregateDevice(createdAggID)
            _ = AudioHardwareDestroyProcessTap(createdTapID)
            hasFailedSinceLastDisable = true
            logFailureOnce("AudioDeviceCreateIOProcIDWithBlock failed (OSStatus \(ioCreateStatus)) (screen ring continues)")
            return
        }

        // Check we weren't paused/disabled mid-setup
        guard shouldCaptureNow() else {
            _ = AudioDeviceDestroyIOProcID(createdAggID, procID)
            _ = AudioHardwareDestroyAggregateDevice(createdAggID)
            _ = AudioHardwareDestroyProcessTap(createdTapID)
            return
        }

        let startStatus = AudioDeviceStart(createdAggID, procID)
        guard startStatus == noErr else {
            _ = AudioDeviceDestroyIOProcID(createdAggID, procID)
            _ = AudioHardwareDestroyAggregateDevice(createdAggID)
            _ = AudioHardwareDestroyProcessTap(createdTapID)
            hasFailedSinceLastDisable = true
            logFailureOnce("AudioDeviceStart failed on system audio tap (OSStatus \(startStatus)) (screen ring continues)")
            return
        }

        self.tapID = createdTapID
        self.aggregateDeviceID = createdAggID
        self.ioProcID = procID
        self.isRunning = true
        self.hasLoggedFailure = false

        let inRate = tapASBD.mSampleRate > 0 ? Int(tapASBD.mSampleRate.rounded()) : 48_000
        let ch = max(1, Int(tapASBD.mChannelsPerFrame))
        print("🔊 System audio ring active via CoreAudio Process Tap (\(inRate) Hz \(ch)ch -> 16 kHz mono Int16 PCM -> \(ringDir))")
        fflush(stdout)
    }

    private func stopLocked() {
        let agg = aggregateDeviceID
        let proc = ioProcID
        let tap = tapID
        let wasRunning = isRunning

        isRunning = false
        ioProcID = nil
        aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)

        if agg != AudioObjectID(kAudioObjectUnknown), let proc {
            if wasRunning {
                _ = AudioDeviceStop(agg, proc)
            }
            _ = AudioDeviceDestroyIOProcID(agg, proc)
        }
        if agg != AudioObjectID(kAudioObjectUnknown) {
            _ = AudioHardwareDestroyAggregateDevice(agg)
        }
        if tap != AudioObjectID(kAudioObjectUnknown) {
            if #available(macOS 14.2, *) {
                _ = AudioHardwareDestroyProcessTap(tap)
            }
        }

        ioQueue.sync {
            self.resamplePhase = 0.0
            self.prevInputSample = 0.0
            self.hasPrevSample = false
        }

        writeQueue.async { [weak self] in
            try? self?.currentHandle?.close()
            self?.currentHandle = nil
            self?.currentChunkSamples = 0
        }
    }

    private func handleIOInput(inInputData: UnsafePointer<AudioBufferList>, asbd: AudioStreamBasicDescription) {
        guard shouldCaptureNow() else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard !buffers.isEmpty else { return }

        let inRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48_000.0
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let defaultChannels = max(1, Int(asbd.mChannelsPerFrame))

        // Extract mono Float32 samples at source sample rate
        var monoFloat: [Float] = []
        if isFloat {
            if isNonInterleaved || buffers.count > 1 {
                guard let firstValid = buffers.first(where: { $0.mData != nil && $0.mDataByteSize > 0 }) else { return }
                let frameCount = Int(firstValid.mDataByteSize) / MemoryLayout<Float>.size
                guard frameCount > 0 else { return }
                monoFloat = [Float](repeating: 0, count: frameCount)
                var validCount = 0
                for bIdx in 0..<buffers.count {
                    guard let ptr = buffers[bIdx].mData?.assumingMemoryBound(to: Float.self),
                          buffers[bIdx].mDataByteSize > 0 else { continue }
                    let n = min(frameCount, Int(buffers[bIdx].mDataByteSize) / MemoryLayout<Float>.size)
                    for i in 0..<n {
                        monoFloat[i] += ptr[i]
                    }
                    validCount += 1
                }
                guard validCount > 0 else { return }
                if validCount > 1 {
                    let inv = 1.0 / Float(validCount)
                    for i in 0..<frameCount { monoFloat[i] *= inv }
                }
            } else {
                guard let ptr = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                      buffers[0].mDataByteSize > 0 else { return }
                let channels = max(1, buffers[0].mNumberChannels > 0 ? Int(buffers[0].mNumberChannels) : defaultChannels)
                let totalFloats = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
                let frameCount = totalFloats / channels
                guard frameCount > 0 else { return }
                monoFloat = [Float](repeating: 0, count: frameCount)
                if channels == 1 {
                    for f in 0..<frameCount { monoFloat[f] = ptr[f] }
                } else {
                    let inv = 1.0 / Float(channels)
                    for f in 0..<frameCount {
                        var sum: Float = 0
                        let base = f * channels
                        for c in 0..<channels { sum += ptr[base + c] }
                        monoFloat[f] = sum * inv
                    }
                }
            }
        } else if asbd.mBitsPerChannel == 16 {
            if isNonInterleaved || buffers.count > 1 {
                guard let firstValid = buffers.first(where: { $0.mData != nil && $0.mDataByteSize > 0 }) else { return }
                let frameCount = Int(firstValid.mDataByteSize) / MemoryLayout<Int16>.size
                guard frameCount > 0 else { return }
                monoFloat = [Float](repeating: 0, count: frameCount)
                var validCount = 0
                for bIdx in 0..<buffers.count {
                    guard let ptr = buffers[bIdx].mData?.assumingMemoryBound(to: Int16.self),
                          buffers[bIdx].mDataByteSize > 0 else { continue }
                    let n = min(frameCount, Int(buffers[bIdx].mDataByteSize) / MemoryLayout<Int16>.size)
                    for i in 0..<n {
                        monoFloat[i] += Float(ptr[i]) / 32768.0
                    }
                    validCount += 1
                }
                guard validCount > 0 else { return }
                if validCount > 1 {
                    let inv = 1.0 / Float(validCount)
                    for i in 0..<frameCount { monoFloat[i] *= inv }
                }
            } else {
                guard let ptr = buffers[0].mData?.assumingMemoryBound(to: Int16.self),
                      buffers[0].mDataByteSize > 0 else { return }
                let channels = max(1, buffers[0].mNumberChannels > 0 ? Int(buffers[0].mNumberChannels) : defaultChannels)
                let totalSamples = Int(buffers[0].mDataByteSize) / MemoryLayout<Int16>.size
                let frameCount = totalSamples / channels
                guard frameCount > 0 else { return }
                monoFloat = [Float](repeating: 0, count: frameCount)
                let inv = 1.0 / (Float(channels) * 32768.0)
                for f in 0..<frameCount {
                    var sum: Float = 0
                    let base = f * channels
                    for c in 0..<channels { sum += Float(ptr[base + c]) }
                    monoFloat[f] = sum * inv
                }
            }
        } else {
            return
        }

        // Convert / phase-continuous linear resample from tap sample rate -> 16 kHz mono Int16 PCM
        let outSamples: [Int16]
        if abs(inRate - sampleRate) <= 1.0 {
            outSamples = monoFloat.map { v in
                let clamped = max(-1.0, min(1.0, v))
                return Int16((clamped * 32767.0).rounded())
            }
        } else {
            let n = monoFloat.count
            let step = inRate / sampleRate
            let maxValidPos = Double(n - 1)
            var pos = hasPrevSample ? resamplePhase : 0.0
            var resampled: [Int16] = []
            resampled.reserveCapacity(Int(Double(n) / step) + 2)

            while pos <= maxValidPos {
                let val: Float
                if pos < 0.0 {
                    let frac = Float(pos + 1.0)
                    val = prevInputSample * (1.0 - frac) + monoFloat[0] * frac
                } else {
                    let idx0 = Int(pos)
                    let frac = Float(pos - Double(idx0))
                    if frac == 0.0 || idx0 >= n - 1 {
                        val = monoFloat[idx0]
                    } else {
                        val = monoFloat[idx0] * (1.0 - frac) + monoFloat[idx0 + 1] * frac
                    }
                }
                let clamped = max(-1.0, min(1.0, val))
                resampled.append(Int16((clamped * 32767.0).rounded()))
                pos += step
            }

            resamplePhase = pos - Double(n)
            prevInputSample = monoFloat[n - 1]
            hasPrevSample = true
            outSamples = resampled
        }

        guard !outSamples.isEmpty else { return }
        let leSamples = outSamples.map { $0.littleEndian }
        let data = leSamples.withUnsafeBytes { Data($0) }
        let sampleCount = outSamples.count
        let chunkTs = Date().timeIntervalSince1970 - Double(sampleCount) / sampleRate
        writeQueue.async { [weak self] in
            self?.appendPCM(data: data, sampleCount: sampleCount, startTs: chunkTs)
        }
    }

    private func openNewChunk(startTs: Double) {
        try? currentHandle?.close()
        currentHandle = nil
        currentChunkSamples = 0

        let ms = Int64((startTs * 1000.0).rounded())
        let path = (ringDir as NSString).appendingPathComponent("\(ms).pcm")
        FileManager.default.createFile(atPath: path, contents: Data())
        excludeFromBackup(path: path)
        currentHandle = FileHandle(forWritingAtPath: path)
        pruneOldChunks()
    }

    private func pruneOldChunks() {
        let maxChunks = max(6, ringMinutes * Int(60.0 / chunkSeconds))
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: ringDir) else { return }
        let pcmFiles: [(String, Int64)] = items.compactMap { name in
            guard name.hasSuffix(".pcm"), let ms = Int64(String(name.dropLast(4))) else { return nil }
            return ((ringDir as NSString).appendingPathComponent(name), ms)
        }.sorted { $0.1 < $1.1 }
        if pcmFiles.count > maxChunks {
            for (path, _) in pcmFiles.prefix(pcmFiles.count - maxChunks) {
                try? fm.removeItem(atPath: path)
            }
        }
    }

    private func appendPCM(data: Data, sampleCount: Int, startTs: Double) {
        if currentHandle == nil || currentChunkSamples >= samplesPerChunk {
            openNewChunk(startTs: startTs)
        }
        guard let fh = currentHandle else { return }
        _ = try? fh.seekToEnd()
        try? fh.write(contentsOf: data)
        currentChunkSamples += sampleCount
    }
}

var globalSystemAudioCapture: SystemAudioRingCapture?

// MARK: - Global F5 Privacy Toggle, Sleep/Lock Resilience & Signals

struct PendingInteraction {
    let ts: Double
    let x: Double
    let y: Double
}

var globalToggleTap: CFMachPort?
var globalSilent = false
var globalCurrentWriter: HEVCChunkWriter?
let globalWriterLock = NSLock()
let globalInteractionLock = NSLock()
var globalPendingInteraction: PendingInteraction? = nil
let kToggleKeyCodes: Set<Int64> = [96, 176]

let globalSuspendLock = NSLock()
var globalIsSystemAsleep = false
var globalIsDisplayAsleep = false
var globalIsScreenLocked = false
var globalLifecycleObservers: [NSObjectProtocol] = []

func isSystemSuspended() -> Bool {
    globalSuspendLock.withLock {
        globalIsSystemAsleep || globalIsDisplayAsleep || globalIsScreenLocked
    }
}

func finalizeActiveWriter() {
    globalWriterLock.lock()
    let w = globalCurrentWriter
    globalCurrentWriter = nil
    globalWriterLock.unlock()
    w?.finishSync()
}

func syncOverlayVisibility() {
    let suspended = isSystemSuspended()
    let shouldShow = !suspended && (isGlowOnPaused() ? isPaused() : !isPaused())
    globalOverlay.setVisible(shouldShow)
}

func installPowerAndLockObservers() {
    let wsCenter = NSWorkspace.shared.notificationCenter
    let distCenter = DistributedNotificationCenter.default()

    let handleSuspend: (String, @escaping () -> Void) -> Void = { reason, update in
        let wasSuspended = isSystemSuspended()
        globalSuspendLock.withLock(update)
        if !wasSuspended && isSystemSuspended() {
            syncOverlayVisibility()
            globalSystemAudioCapture?.syncState()
            DispatchQueue.global(qos: .utility).async { finalizeActiveWriter() }
            print("💤 [\(reason)] Screen capture auto-suspended")
            fflush(stdout)
        }
    }

    let handleResume: (String, @escaping () -> Void) -> Void = { reason, update in
        let wasSuspended = isSystemSuspended()
        globalSuspendLock.withLock(update)
        if wasSuspended && !isSystemSuspended() {
            if let tap = globalToggleTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            syncOverlayVisibility()
            globalSystemAudioCapture?.syncState()
            print("☀️  [\(reason)] Screen capture resumed")
            fflush(stdout)
        } else if !isSystemSuspended() {
            if let tap = globalToggleTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
        }
    }

    globalLifecycleObservers.append(wsCenter.addObserver(
        forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
    ) { _ in
        handleSuspend("willSleep") { globalIsSystemAsleep = true }
    })

    globalLifecycleObservers.append(wsCenter.addObserver(
        forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { _ in
        handleResume("didWake") {
            globalIsSystemAsleep = false
            globalIsDisplayAsleep = false
        }
    })

    globalLifecycleObservers.append(wsCenter.addObserver(
        forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main
    ) { _ in
        handleSuspend("screensDidSleep") { globalIsDisplayAsleep = true }
    })

    globalLifecycleObservers.append(wsCenter.addObserver(
        forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
    ) { _ in
        handleResume("screensDidWake") { globalIsDisplayAsleep = false }
    })

    globalLifecycleObservers.append(distCenter.addObserver(
        forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
    ) { _ in
        handleSuspend("screenIsLocked") { globalIsScreenLocked = true }
    })

    globalLifecycleObservers.append(distCenter.addObserver(
        forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
    ) { _ in
        handleResume("screenIsUnlocked") {
            globalIsScreenLocked = false
            globalIsSystemAsleep = false
            globalIsDisplayAsleep = false
        }
    })
}

func togglePrivacyPause() {
    let nextPaused = !isPaused()
    setPaused(nextPaused)
    syncOverlayVisibility()
    globalSystemAudioCapture?.syncState()
    if nextPaused {
        DispatchQueue.global(qos: .utility).async { finalizeActiveWriter() }
    }
    let parent = getppid()
    if parent > 1 { kill(parent, SIGUSR1) }
    if nextPaused {
        playSound("Basso", silent: globalSilent)
        print("⏸️  [F5] Privacy pause ON — screen + mic paused")
    } else {
        playSound("Tink", silent: globalSilent)
        print("▶️  [F5] Privacy pause OFF — screen + mic resumed")
    }
    fflush(stdout)
}

var globalSigUsr1Source: DispatchSourceSignal?
var globalSigUsr2Source: DispatchSourceSignal?
var globalSigTermSource: DispatchSourceSignal?
var globalSigIntSource: DispatchSourceSignal?

func installSignalHandlers() {
    signal(SIGUSR1, SIG_IGN)
    let s1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    s1.setEventHandler { togglePrivacyPause() }
    s1.resume()
    globalSigUsr1Source = s1

    signal(SIGUSR2, SIG_IGN)
    let s2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
    s2.setEventHandler {
        syncOverlayVisibility()
        globalSystemAudioCapture?.syncState()
    }
    s2.resume()
    globalSigUsr2Source = s2

    let shutdown: () -> Void = {
        globalSystemAudioCapture?.stopSync()
        finalizeActiveWriter()
        exit(0)
    }
    signal(SIGTERM, SIG_IGN)
    let st = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
    st.setEventHandler(handler: shutdown)
    st.resume()
    globalSigTermSource = st

    signal(SIGINT, SIG_IGN)
    let si = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .userInitiated))
    si.setEventHandler(handler: shutdown)
    si.resume()
    globalSigIntSource = si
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
    if type == .leftMouseUp {
        // Record interaction cue (click or end of drag-to-select) + CG coords so capture loop grabs keyframe + AX breadcrumb
        let now = Date().timeIntervalSince1970
        let loc = event.location
        globalInteractionLock.withLock {
            globalPendingInteraction = PendingInteraction(ts: now, x: Double(loc.x), y: Double(loc.y))
        }
        return Unmanaged.passUnretained(event)
    }
    if type == .keyDown || type == .keyUp {
        let kc = event.getIntegerValueField(.keyboardEventKeycode)
        if kToggleKeyCodes.contains(kc) {
            if type == .keyDown {
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if !isRepeat { togglePrivacyPause() }
            }
            return nil
        }
    }
    return Unmanaged.passUnretained(event)
}

func installF5ToggleTap(silent: Bool) {
    globalSilent = silent
    let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        | CGEventMask(1 << CGEventType.keyUp.rawValue)
        | CGEventMask(1 << CGEventType.leftMouseUp.rawValue)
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

// MARK: - Hardware HEVC Ring Daemon

func runRingDaemon(config: Config) {
    try? FileManager.default.createDirectory(atPath: config.ringDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: config.outDir, withIntermediateDirectories: true)
    excludeFromBackup(path: config.ringDir)

    if let oldPid = readDaemonPid(), oldPid != getpid() {
        kill(oldPid, SIGTERM)
        usleep(200_000)
    }
    writeDaemonPid()
    setPaused(false)

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    installF5ToggleTap(silent: config.silent)
    installSignalHandlers()
    installPowerAndLockObservers()
    syncOverlayVisibility()

    let sysAudioDir = defaultSenseRootDir() + "/audio/system-ring"
    let sysAudio = SystemAudioRingCapture(ringDir: sysAudioDir, ringMinutes: 10)
    globalSystemAudioCapture = sysAudio
    sysAudio.syncState()

    print("🖥️  agy-screen (hardware HEVC .mp4 + AX ring buffer)")
    print("   Codec:    HEVC (hvc1) fragmented \(Int(config.chunkSeconds))s chunks via Apple Media Engine")
    print("   Rate:     \(config.fps) fps (change-gated diff >= \(config.diffThreshold))")
    print("   Ring cap: \(config.ringMinutes) min / \(config.maxDiskMB) MB max in \(config.ringDir)")
    print("   Privacy:  Press [F5] anytime to pause/resume mic + screen (sensitive apps/fields auto-skipped)\n")
    fflush(stdout)

    let pollInterval = 1.0 / max(config.fps, 0.1)
    let latestTmp = (config.ringDir as NSString).appendingPathComponent(".latest.tmp.jpg")
    let latestDst = (config.ringDir as NSString).appendingPathComponent("latest.jpg")

    Task.detached(priority: .utility) {
        var lastLuma: [UInt8]? = nil
        var lastAppWin = ""
        var lastLoggedSig = ""
        var lastLoggedTs: Double = 0
        var lastPollTs: Double = 0
        var ticks = 0

        while true {
            let nowLoop = Date().timeIntervalSince1970
            // Check if a click/selection mouseUp happened >= 100ms ago (lets UI render the blue highlight first!)
            let firedInteraction: PendingInteraction? = globalInteractionLock.withLock {
                if let pending = globalPendingInteraction, (nowLoop - pending.ts) >= 0.10 {
                    globalPendingInteraction = nil
                    return pending
                }
                return nil
            }
            let dueForPoll = (nowLoop - lastPollTs) >= pollInterval

            if firedInteraction == nil && !dueForPoll {
                try? await Task.sleep(nanoseconds: 60_000_000) // 60ms lightweight wake check
                continue
            }

            // Never call SCShareableContent when paused, asleep/locked, or Screen Recording permission is missing
            if !isPaused() && !isSystemSuspended() && CGPreflightScreenCaptureAccess() {
                lastPollTs = nowLoop
                let ax = captureFrontmostAX()
                if isSensitiveContext(ax: ax) {
                    continue
                }

                var clickX: Int? = nil
                var clickY: Int? = nil
                var clickTarget: String? = nil
                var selectedText: String? = nil
                if let interaction = firedInteraction {
                    let crumb = captureClickBreadcrumb(x: interaction.x, y: interaction.y)
                    if crumb.isSecureHit {
                        continue
                    }
                    clickX = Int(interaction.x.rounded())
                    clickY = Int(interaction.y.rounded())
                    clickTarget = crumb.clickTarget
                    selectedText = crumb.selectedText
                }

                do {
                    let rawImg = try await captureActiveDisplayImage()
                    let scaled = downscaleEven(rawImg, maxWidth: config.maxWidth)
                    let luma = computeTinyLuma(scaled)
                    let appWin = "\(ax.app)|\(ax.window)"
                    let diff = lastLuma.map { lumaMAD($0, luma) } ?? 100.0
                    let appChanged = appWin != lastAppWin

                    let nowTs = Date().timeIntervalSince1970

                    // Rotate chunk if dimensions changed or chunk duration exceeded
                    let (curW, needRotate): (HEVCChunkWriter?, Bool) = globalWriterLock.withLock {
                        let w = globalCurrentWriter
                        let rot = w == nil
                            || w!.width != scaled.width
                            || w!.height != scaled.height
                            || (nowTs - w!.startTs) >= config.chunkSeconds
                        if rot { globalCurrentWriter = nil }
                        return (w, rot)
                    }

                    if needRotate, let oldW = curW {
                        oldW.finishSync()
                    }

                    if firedInteraction != nil || diff >= config.diffThreshold || appChanged || needRotate {
                        let activeW: HEVCChunkWriter? = globalWriterLock.withLock {
                            if globalCurrentWriter == nil {
                                let ms = Int64((nowTs * 1000.0).rounded())
                                let chunkPath = (config.ringDir as NSString).appendingPathComponent("\(ms).mp4")
                                globalCurrentWriter = try? HEVCChunkWriter(
                                    path: chunkPath,
                                    startTs: nowTs,
                                    width: scaled.width,
                                    height: scaled.height
                                )
                            }
                            return globalCurrentWriter
                        }

                        if let w = activeW, let offsetSec = w.append(image: scaled, atTs: nowTs) {
                            // Keep one overwritten latest.jpg for instant <5s live queries
                            if writeJPEG(scaled, to: URL(fileURLWithPath: latestTmp), quality: 0.72) {
                                _ = try? FileManager.default.replaceItemAt(
                                    URL(fileURLWithPath: latestDst),
                                    withItemAt: URL(fileURLWithPath: latestTmp)
                                )
                            }

                            let trig = (firedInteraction != nil) ? "click" : (appChanged ? "app" : "poll")
                            let ev = ScreenEvent(
                                ts: nowTs,
                                path: w.path,
                                offset: (offsetSec * 100).rounded() / 100,
                                app: ax.app,
                                bundleId: ax.bundleId,
                                window: ax.window,
                                focusedRole: ax.focusedRole,
                                focusedText: ax.focusedText,
                                diff: (diff * 10).rounded() / 10,
                                trigger: trig,
                                clickX: clickX,
                                clickY: clickY,
                                clickTarget: clickTarget,
                                selectedText: selectedText
                            )
                            appendEvent(ev, to: config.eventsPath)
                            let sig = "\(ax.app)|\(ax.window)|\(ax.focusedText.prefix(60))"
                            let hasClickBreadcrumb = (clickTarget?.isEmpty == false) || (selectedText?.isEmpty == false)
                            if hasClickBreadcrumb || sig != lastLoggedSig || (nowTs - lastLoggedTs >= 12.0 && diff >= 8.0) {
                                appendActivityLog(ev, to: config.activityLogPath)
                                lastLoggedSig = sig
                                lastLoggedTs = nowTs
                            }
                            lastLuma = luma
                            lastAppWin = appWin
                        }
                    }

                    ticks += 1
                    if ticks % 20 == 0 {
                        let curPath = globalWriterLock.withLock { globalCurrentWriter?.path }
                        pruneRing(config: config, activeChunkPath: curPath)
                    }
                } catch {
                    fputs("⚠️  Screen capture error: \(error.localizedDescription)\n", stderr)
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            } else {
                lastPollTs = nowLoop
            }
        }
    }

    app.run()
}

// MARK: - Query Commands (--status, --timeline, --overview, --frame, --sync-video)

func runStatus(config: Config) {
    if let pid = readDaemonPid() {
        let state = isPaused() ? "PAUSED (F5)" : "running"
        print("Daemon:   \(state) (pid \(pid))")
    } else {
        print("Daemon:   stopped")
    }
    let fm = FileManager.default
    let all = (try? fm.contentsOfDirectory(atPath: config.ringDir)) ?? []
    let mp4s = all.filter { $0.hasSuffix(".mp4") }
    let jpgs = all.filter { $0.hasSuffix(".jpg") && $0 != "latest.jpg" }
    var totalBytes: UInt64 = 0
    for f in mp4s + jpgs {
        let p = (config.ringDir as NSString).appendingPathComponent(f)
        if let sz = (try? fm.attributesOfItem(atPath: p))?[.size] as? UInt64 {
            totalBytes += sz
        }
    }
    let eventsCount = loadEvents(path: config.eventsPath).filter { fm.fileExists(atPath: $0.path) }.count
    print(String(
        format: "Ring:     %d HEVC chunks (%d indexed frames, %.2f MB)",
        mp4s.count, eventsCount, Double(totalBytes) / (1024 * 1024)
    ))
    print("Data dir: \(config.baseDir)")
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
    if chosen.path.hasSuffix(".jpg") {
        print(chosen.path)
        return
    }
    let extractor = FrameExtractorCache(ringDir: config.ringDir)
    var decodedCG = extractor.extract(event: chosen)
    if decodedCG == nil {
        // Fallback when hitting a brand-new open HEVC chunk whose first fMP4 fragment hasn't flushed yet
        let latestPath = (config.ringDir as NSString).appendingPathComponent("latest.jpg")
        if abs(Date().timeIntervalSince1970 - chosen.ts) < 30.0,
           let cgLatest = loadCGImage(at: latestPath) {
            decodedCG = cgLatest
        } else {
            // Try nearest earlier event in a flushed chunk
            for alt in events.reversed() where alt.ts < chosen.ts && alt.path != chosen.path {
                if let cgAlt = extractor.extract(event: alt) {
                    decodedCG = cgAlt
                    break
                }
            }
        }
    }
    guard let cg = decodedCG else {
        fputs("❌ Failed to decode HEVC frame from \(chosen.path) @ \(chosen.offset ?? 0)s\n", stderr)
        exit(1)
    }
    try? FileManager.default.createDirectory(atPath: config.outDir, withIntermediateDirectories: true)
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "yyyyMMdd-HHmmss"
    let outPath = (config.outDir as NSString).appendingPathComponent("frame-\(df.string(from: Date(timeIntervalSince1970: chosen.ts))).jpg")
    guard writeJPEG(cg, to: URL(fileURLWithPath: outPath), quality: 0.82) else {
        fputs("❌ Failed to write extracted JPEG.\n", stderr)
        exit(1)
    }
    print(outPath)
}

func lookupAudioTimeBounds(audioPath: String) -> (Double, Double)? {
    let targetName = (audioPath as NSString).lastPathComponent
    let senseAudio = defaultSenseRootDir() + "/audio"
    let legacyPtt = FileManager.default.homeDirectoryForCurrentUser.path + "/Desktop/agy-ptt"
    var metaFiles = [
        senseAudio + "/clips/meta.jsonl",
        senseAudio + "/clips/clips-meta.jsonl",
        senseAudio + "/inbox.jsonl",
    ]
    if audioPath.hasPrefix(legacyPtt) {
        metaFiles += [
            legacyPtt + "/clips/meta.jsonl",
            legacyPtt + "/clips/clips-meta.jsonl",
            legacyPtt + "/inbox.jsonl",
        ]
    }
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

    var selected: [(ev: ScreenEvent, ts: Double)] = []
    if let anchor = allEvents.last(where: { $0.ts <= startTs }) {
        selected.append((anchor, startTs))
    }
    for ev in allEvents where ev.ts > startTs && ev.ts <= endTs {
        selected.append((ev, ev.ts))
    }
    if selected.isEmpty {
        let mid = (startTs + endTs) / 2.0
        let closest = allEvents.min(by: { abs($0.ts - mid) < abs($1.ts - mid) })!
        selected.append((closest, startTs))
    }

    // Extract keyframes into a temp dir so HEVC chunks + legacy JPEGs work seamlessly
    let tmpDir = "/tmp/agy-sync-\(getpid())"
    try? FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tmpDir) }

    let extractor = FrameExtractorCache(ringDir: config.ringDir)
    var timelineFrames: [(path: String, ts: Double)] = []
    for (idx, item) in selected.enumerated() {
        if item.ev.path.hasSuffix(".jpg") {
            timelineFrames.append((item.ev.path, item.ts))
        } else if let cg = extractor.extract(event: item.ev) {
            let tmpJpg = "\(tmpDir)/f-\(idx).jpg"
            if writeJPEG(cg, to: URL(fileURLWithPath: tmpJpg), quality: 0.78) {
                timelineFrames.append((tmpJpg, item.ts))
            }
        }
    }
    guard !timelineFrames.isEmpty else {
        fputs("❌ Could not decode any frames for [\(startTs)..\(endTs)].\n", stderr)
        exit(1)
    }

    var concatLines = ""
    for idx in 0..<timelineFrames.count {
        let cur = timelineFrames[idx]
        let nextTs = (idx + 1 < timelineFrames.count) ? timelineFrames[idx + 1].ts : endTs
        let dur = max(0.1, nextTs - cur.ts)
        let escaped = cur.path.replacingOccurrences(of: "'", with: "'\\''")
        concatLines += "file '\(escaped)'\n"
        concatLines += String(format: "duration %.3f\n", dur)
    }
    let lastEscaped = timelineFrames.last!.path.replacingOccurrences(of: "'", with: "'\\''")
    concatLines += "file '\(lastEscaped)'\n"

    try? FileManager.default.createDirectory(atPath: config.outDir, withIntermediateDirectories: true)
    let listPath = "\(tmpDir)/concat.txt"
    try? concatLines.write(toFile: listPath, atomically: true, encoding: .utf8)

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

    let extractor = FrameExtractorCache(ringDir: config.ringDir)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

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
        let cellTop = canvasH - pad - row * (tileH + headerH + pad)
        let imgY = cellTop - headerH - tileH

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

        let tileRect = NSRect(x: x, y: imgY, width: tileW, height: tileH)
        NSColor(calibratedRed: 0.02, green: 0.02, blue: 0.03, alpha: 1.0).setFill()
        tileRect.fill()

        if let cgImg = extractor.extract(event: ev) {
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
            let loc = ev.offset.map { String(format: "%@@%.1fs", (ev.path as NSString).lastPathComponent, $0) } ?? ev.path
            fputs(String(format: "[F%d] %@ (ts=%.1f) %@ — %@ -> %@\n", idx + 1, formatHMS(ev.ts), ev.ts, ev.app, ev.window, loc), stderr)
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
    agy-screen — Zero-ML Hardware HEVC (.mp4) + AX Ring Buffer for Antigravity

    Usage:
      agy-screen --ring [options]         Start continuous change-gated HEVC + AX ring daemon (F5 toggles privacy pause)
      agy-screen --status                 Show daemon status, HEVC chunk stats, and current frontmost app/window
      agy-screen --timeline [--last 180]  Print compact grouped activity timeline with AX focus metadata
      agy-screen --overview [--last 180]  Render a visual contact-sheet PNG (default 4x2; supports 6x5 dense mosaic)
      agy-screen --frame [--at <ts>]      Extract exact 1440px JPEG frame closest to <ts> (or latest)
      agy-screen --sync-video --audio <m4a> [--from <ts> --to <ts>]
                                          Lazily mux wall-clock aligned screen frames + audio into a tiny .mp4
      agy-screen --ax                     Dump compact Accessibility outline (with deep DOM for Chrome/Electron)
      agy-screen --stop-daemon            Stop the running --ring daemon

    Options:
      --fps <N>             Polling rate in fps (default: 1.0)
      --chunk-sec <N>       HEVC .mp4 chunk length in seconds (default: 60)
      --ring-minutes <N>    Max ring buffer length in minutes (default: 180 = 3h)
      --max-disk-mb <N>     Safety disk cap in MB (default: 500)
      --last <sec>          Window in seconds for --timeline / --overview (default: 180)
      --at <ts>             Unix timestamp for --frame
      --cols <N> --rows <N> Contact-sheet grid size for --overview (default: 4x2)
      --silent              Disable F5 pause/resume feedback sounds
                            (Data dir: AGY_SENSE_DIR/screen, default ~/Library/Application Support/AgySense/screen)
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
    case "--fps":
        i += 1; if i < args.count, let v = Double(args[i]) { cfg.fps = v }
    case "--chunk-sec":
        i += 1; if i < args.count, let v = Double(args[i]) { cfg.chunkSeconds = max(10, v) }
    case "--ring-minutes":
        i += 1; if i < args.count, let v = Int(args[i]) { cfg.ringMinutes = max(1, v) }
    case "--max-disk-mb":
        i += 1; if i < args.count, let v = Int(args[i]) { cfg.maxDiskMB = max(50, v) }
    case "--last":
        i += 1; if i < args.count, let v = Double(args[i]) { cfg.lastSeconds = max(5, v) }
    case "--at":
        i += 1; if i < args.count, let v = Double(args[i]) { cfg.atTs = v }
    case "--from":
        i += 1; if i < args.count, let v = Double(args[i]) { cfg.fromTs = v }
    case "--to":
        i += 1; if i < args.count, let v = Double(args[i]) { cfg.toTs = v }
    case "--audio":
        i += 1; if i < args.count { cfg.audioPath = args[i] }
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
