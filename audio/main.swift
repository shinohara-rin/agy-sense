import AVFoundation
import AppKit
import CoreGraphics
import Foundation
import Speech

// MARK: - Constants

let kSampleRate: Double = 16_000
let kSamplesPer100ms: Int = 1_600
let kChunkSeconds: Double = 10.0
let kSamplesPerChunk: Int = Int(kSampleRate * kChunkSeconds)

// MARK: - Config

enum TriggerKey: String {
    case rightOption = "right-option"
    case rightCommand = "right-command"
    case rightControl = "right-control"
    case fn = "fn"

    var keyCode: Int64 {
        switch self {
        case .rightOption: return 61
        case .rightCommand: return 54
        case .rightControl: return 62
        case .fn: return 63
        }
    }

    var flagMask: CGEventFlags {
        switch self {
        case .rightOption: return .maskAlternate
        case .rightCommand: return .maskCommand
        case .rightControl: return .maskControl
        case .fn: return .maskSecondaryFn
        }
    }

    var label: String {
        switch self {
        case .rightOption: return "Right Option (右 ⌥)"
        case .rightCommand: return "Right Command (右 ⌘)"
        case .rightControl: return "Right Control (右 ⌃)"
        case .fn: return "Fn / Globe"
        }
    }
}

enum Mode {
    case ring
    case daemon
    case status
    case timeline
    case thumbnail
    case slice
    case expand
    case waitNext
    case initSession
    case stopSession
    case stopDaemon
    case once
    case paste
    case tui
}

enum AsrBackend: String {
    case auto = "auto"
    case sensevoice = "sensevoice"
    case paraformer = "paraformer"
    case apple = "apple"
}

enum SubmitMode {
    case none
    case enter
    case cmdEnter
}

struct Config {
    var mode: Mode = .ring
    var key: TriggerKey = .rightCommand
    var baseDir: String = FileManager.default.homeDirectoryForCurrentUser.path + "/Desktop/agy-ptt"
    var outputDir: String = ""
    var ringDir: String = ""
    var inboxPath: String = ""
    var sessionId: String = "default"
    var prefix: String = "🎙️ "
    var autoPaste: Bool = true
    var autoSend: Bool = true
    var ringForcePaste: Bool = false
    var smartPaste: Bool = true
    var submitMode: SubmitMode = .none
    var timeoutSeconds: TimeInterval = 0
    var silent: Bool = false
    var useWav: Bool = false
    var minDuration: TimeInterval = 0.35
    var ringMinutes: Int = 10
    var tapThreshold: TimeInterval = 0.40
    var preRoll: TimeInterval = 0.55
    var postRoll: TimeInterval = 0.55
    var maxCommitLookback: TimeInterval = 120.0

    // Query / slice / thumbnail options
    var lastSeconds: TimeInterval = 60.0
    var fromTs: TimeInterval? = nil
    var toTs: TimeInterval? = nil
    var expandClip: String = ""
    var expandBefore: TimeInterval = 3.0
    var expandAfter: TimeInterval = 2.0
    var asrBackend: AsrBackend = .auto
    var asrLocale: String = Locale.preferredLanguages.first ?? Locale.current.identifier
    var asrModelDir: String = ""

    mutating func finalizePaths() {
        if outputDir.isEmpty { outputDir = baseDir + "/clips" }
        if ringDir.isEmpty { ringDir = baseDir + "/ring" }
        if inboxPath.isEmpty { inboxPath = baseDir + "/inbox.jsonl" }
    }
}

func activeMarkerPath(sessionId: String) -> String { "/tmp/agy-ptt-active.\(sessionId)" }
func cursorFilePath(sessionId: String) -> String { "/tmp/agy-ptt-cursor.\(sessionId)" }
let kOwnerFilePath = "/tmp/agy-ptt-owner"
let kDaemonPidPath = "/tmp/agy-ptt-daemon.pid"

func readCurrentOwner() -> String? {
    guard let s = try? String(contentsOfFile: kOwnerFilePath, encoding: .utf8) else { return nil }
    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

func clearAllActiveMarkers(except keepSessionId: String? = nil) {
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(atPath: "/tmp") else { return }
    for name in items where name.hasPrefix("agy-ptt-active.") {
        let sid = String(name.dropFirst("agy-ptt-active.".count))
        if let keep = keepSessionId, sid == keep { continue }
        try? fm.removeItem(atPath: "/tmp/\(name)")
    }
}

func isProcessAlive(_ pid: Int32) -> Bool {
    guard pid > 0 else { return false }
    return kill(pid, 0) == 0
}

func readDaemonPid() -> Int32? {
    guard let s = try? String(contentsOfFile: kDaemonPidPath, encoding: .utf8),
          let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)),
          isProcessAlive(pid) else {
        return nil
    }
    return pid
}

func writeDaemonPid() {
    try? "\(getpid())\n".write(toFile: kDaemonPidPath, atomically: true, encoding: .utf8)
}

func pruneOldClips(outputDir: String, maxCount: Int = 200) {
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(atPath: outputDir) else { return }
    let audioFiles: [(URL, Date)] = items.compactMap { name in
        let lower = name.lowercased()
        guard lower.hasSuffix(".m4a") || lower.hasSuffix(".wav") else { return nil }
        let url = URL(fileURLWithPath: outputDir).appendingPathComponent(name)
        let mtime = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
        return (url, mtime)
    }.sorted { $0.1 < $1.1 }

    if audioFiles.count > maxCount {
        for (url, _) in audioFiles.prefix(audioFiles.count - maxCount) {
            try? fm.removeItem(at: url)
        }
    }
}

func printHelp() {
    print("""
    agy-ptt — Zero-gap Push-to-Talk & Ring-Buffer Voice Inbox for Antigravity

    Usage:
      ./agy-ptt --ring [options]                  Continuous rolling ring buffer (default)
                                                  • Tap 右 ⌘ (<0.4s): "voice Enter" — commits speech since last tap
                                                  • Hold 右 ⌘ (≥0.4s): commits exact hold span (+0.55s pre/post-roll)
      ./agy-ptt --daemon [options]                On-demand PTT inbox daemon (only opens mic while holding key)
      ./agy-ptt --status                          Show daemon status, active session owner, and ring buffer stats
      ./agy-ptt --stop-daemon                     Stop the running --ring / --daemon recorder process
      ./agy-ptt --timeline [--last 60]            Print compact ASCII speech timeline of recent ring buffer
      ./agy-ptt --thumbnail [--last 180] [--asr auto|sensevoice|paraformer|apple]
                                                  Lazy on-demand rough ASR thumbnails of recent ring speech (0 MB idle RAM)
      ./agy-ptt --slice --from <ts> --to <ts>     Extract an exact timestamp window from ring buffer to clips/
      ./agy-ptt --slice --last <sec>              Extract the last N seconds from ring buffer to clips/
      ./agy-ptt --expand <clip> [--before 3] [--after 2]
                                                  Expand a previous inbox clip earlier/later using ring buffer
      ./agy-ptt --wait-next --session <id>        Block until next unread clip in inbox.jsonl, print path(s), exit
      ./agy-ptt --init-session <id>               Mark session active and set cursor to current end of inbox.jsonl
      ./agy-ptt --stop-session <id>               Clear session active marker and cursor
      ./agy-ptt --once [options]                  Record a single global PTT clip, print its path, and exit
      ./agy-ptt --paste [options]                 Legacy clipboard paste + Return mode
      ./agy-ptt --tui [options]                   Zero-permission terminal Enter-to-record mode

    Options:
      --key <name>          right-command (default), right-option, right-control, fn
      --paste-ring          In --ring mode, always paste "🎙️ <path>" into focused box (restores clipboard)
      --no-smart-paste      In --ring mode, never auto-paste to browser / when no session owns focus
      --send                After pasting in --ring mode, also press Return
      --send-cmd-enter      After pasting in --ring mode, also press Cmd+Return (e.g. Plannotator Inbox)
      --ring-minutes <N>    Max rolling ring buffer length in minutes (default: 10 ≈ 19 MB)
      --dir <path>          Clips directory (default: ~/Desktop/agy-ptt/clips)
      --ring-dir <path>     Ring buffer directory (default: ~/Desktop/agy-ptt/ring)
      --inbox <path>        Inbox JSONL path (default: ~/Desktop/agy-ptt/inbox.jsonl)
      --session <id>        Session/conversation ID for cursor & active marker
      --timeout <sec>       Optional timeout in seconds for --once / --wait-next
      --asr <backend>       ASR thumbnail backend: auto (default: sensevoice->paraformer->apple), sensevoice, paraformer, apple
      --asr-locale <id>     Locale for Apple Speech backend (default: system locale)
      --asr-model-dir <dir> Custom sherpa-onnx model directory
      --wav                 Save WAV instead of M4A (AAC)
      --silent              Disable Tink/Pop/Basso feedback sounds
      -h, --help            Show this help
    """)
}

func parseArgs() -> Config {
    var cfg = Config()
    let args = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            printHelp()
            exit(0)
        case "--ring":
            cfg.mode = .ring
        case "--daemon":
            cfg.mode = .daemon
        case "--status":
            cfg.mode = .status
        case "--stop-daemon":
            cfg.mode = .stopDaemon
        case "--timeline":
            cfg.mode = .timeline
        case "--thumbnail":
            cfg.mode = .thumbnail
            if !args.contains("--last") { cfg.lastSeconds = 180.0 }
        case "--asr":
            i += 1
            guard i < args.count, let b = AsrBackend(rawValue: args[i].lowercased()) else {
                fputs("Invalid --asr. Choices: auto, sensevoice, paraformer, apple\n", stderr)
                exit(1)
            }
            cfg.asrBackend = b
        case "--asr-locale":
            i += 1
            guard i < args.count else { fputs("Missing --asr-locale\n", stderr); exit(1) }
            cfg.asrLocale = args[i]
        case "--asr-model-dir":
            i += 1
            guard i < args.count else { fputs("Missing --asr-model-dir\n", stderr); exit(1) }
            cfg.asrModelDir = (args[i] as NSString).expandingTildeInPath
        case "--slice":
            cfg.mode = .slice
        case "--expand":
            cfg.mode = .expand
            i += 1
            guard i < args.count else {
                fputs("Missing clip path for --expand\n", stderr)
                exit(1)
            }
            cfg.expandClip = (args[i] as NSString).expandingTildeInPath
        case "--wait-next":
            cfg.mode = .waitNext
        case "--init-session":
            cfg.mode = .initSession
            i += 1
            guard i < args.count else {
                fputs("Missing session ID for --init-session\n", stderr)
                exit(1)
            }
            cfg.sessionId = args[i]
        case "--stop-session":
            cfg.mode = .stopSession
            i += 1
            guard i < args.count else {
                fputs("Missing session ID for --stop-session\n", stderr)
                exit(1)
            }
            cfg.sessionId = args[i]
        case "--once":
            cfg.mode = .once
        case "--paste":
            if cfg.mode == .ring && args.contains("--ring") {
                cfg.ringForcePaste = true
            } else {
                cfg.mode = .paste
            }
        case "--paste-ring":
            cfg.mode = .ring
            cfg.ringForcePaste = true
        case "--no-smart-paste":
            cfg.smartPaste = false
        case "--send":
            cfg.submitMode = .enter
        case "--send-cmd-enter":
            cfg.submitMode = .cmdEnter
        case "--tui":
            cfg.mode = .tui
        case "--session":
            i += 1
            guard i < args.count else { fputs("Missing --session\n", stderr); exit(1) }
            cfg.sessionId = args[i]
        case "--ring-minutes":
            i += 1
            guard i < args.count, let m = Int(args[i]), m >= 1 else {
                fputs("Invalid --ring-minutes\n", stderr); exit(1)
            }
            cfg.ringMinutes = m
        case "--last":
            i += 1
            guard i < args.count, let s = TimeInterval(args[i]), s > 0 else {
                fputs("Invalid --last\n", stderr); exit(1)
            }
            cfg.lastSeconds = s
        case "--from":
            i += 1
            guard i < args.count, let ts = TimeInterval(args[i]) else {
                fputs("Invalid --from\n", stderr); exit(1)
            }
            cfg.fromTs = ts
        case "--to":
            i += 1
            guard i < args.count, let ts = TimeInterval(args[i]) else {
                fputs("Invalid --to\n", stderr); exit(1)
            }
            cfg.toTs = ts
        case "--before":
            i += 1
            guard i < args.count, let s = TimeInterval(args[i]), s >= 0 else {
                fputs("Invalid --before\n", stderr); exit(1)
            }
            cfg.expandBefore = s
        case "--after":
            i += 1
            guard i < args.count, let s = TimeInterval(args[i]), s >= 0 else {
                fputs("Invalid --after\n", stderr); exit(1)
            }
            cfg.expandAfter = s
        case "--no-send":
            cfg.autoSend = false
        case "--copy-only":
            cfg.autoPaste = false
            cfg.autoSend = false
        case "--raw":
            cfg.prefix = ""
        case "--wav":
            cfg.useWav = true
        case "--silent":
            cfg.silent = true
        case "--timeout":
            i += 1
            guard i < args.count, let t = TimeInterval(args[i]), t >= 0 else {
                fputs("Invalid --timeout\n", stderr); exit(1)
            }
            cfg.timeoutSeconds = t
        case "--key":
            i += 1
            guard i < args.count, let k = TriggerKey(rawValue: args[i]) else {
                fputs("Invalid --key. Choices: right-option, right-command, right-control, fn\n", stderr)
                exit(1)
            }
            cfg.key = k
        case "--dir":
            i += 1
            guard i < args.count else { fputs("Missing --dir\n", stderr); exit(1) }
            cfg.outputDir = (args[i] as NSString).expandingTildeInPath
        case "--ring-dir":
            i += 1
            guard i < args.count else { fputs("Missing --ring-dir\n", stderr); exit(1) }
            cfg.ringDir = (args[i] as NSString).expandingTildeInPath
        case "--inbox":
            i += 1
            guard i < args.count else { fputs("Missing --inbox\n", stderr); exit(1) }
            cfg.inboxPath = (args[i] as NSString).expandingTildeInPath
        case "--prefix":
            i += 1
            guard i < args.count else { fputs("Missing --prefix\n", stderr); exit(1) }
            cfg.prefix = args[i]
        default:
            fputs("Unknown option: \(arg)\n", stderr)
            exit(1)
        }
        i += 1
    }
    cfg.finalizePaths()
    return cfg
}

// MARK: - Inbox Helpers

struct InboxEntry {
    let ts: Double
    let startTs: Double?
    let endTs: Double?
    let duration: Double
    let path: String
    let trigger: String?
}

func ensureInboxExists(at path: String) {
    let fm = FileManager.default
    let dir = (path as NSString).deletingLastPathComponent
    try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    if !fm.fileExists(atPath: path) {
        fm.createFile(atPath: path, contents: Data())
    }
}

func currentFileSize(at path: String) -> UInt64 {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let size = attrs[.size] as? NSNumber else {
        return 0
    }
    return size.uint64Value
}

func clipsMetaPath(outputDir: String) -> String {
    (outputDir as NSString).appendingPathComponent("meta.jsonl")
}

func appendInboxEntry(
    inboxPath: String,
    audioPath: String,
    duration: TimeInterval,
    startTs: TimeInterval? = nil,
    endTs: TimeInterval? = nil,
    trigger: String? = nil
) {
    ensureInboxExists(at: inboxPath)
    var entry: [String: Any] = [
        "ts": (Date().timeIntervalSince1970 * 1000).rounded() / 1000,
        "duration": (duration * 100).rounded() / 100,
        "path": audioPath,
    ]
    if let s = startTs { entry["start_ts"] = (s * 1000).rounded() / 1000 }
    if let e = endTs { entry["end_ts"] = (e * 1000).rounded() / 1000 }
    if let tr = trigger { entry["trigger"] = tr }

    guard let jsonData = try? JSONSerialization.data(withJSONObject: entry, options: []),
          var line = String(data: jsonData, encoding: .utf8) else {
        return
    }
    line.append("\n")
    guard let data = line.data(using: .utf8) else { return }

    if let fh = FileHandle(forWritingAtPath: inboxPath) {
        defer { try? fh.close() }
        _ = try? fh.seekToEnd()
        try? fh.write(contentsOf: data)
    }
}

func loadAllInboxEntries(inboxPath: String) -> [InboxEntry] {
    guard let text = try? String(contentsOfFile: inboxPath, encoding: .utf8) else { return [] }
    var result: [InboxEntry] = []
    for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
        guard let data = rawLine.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = obj["path"] as? String else { continue }
        let ts = obj["ts"] as? Double ?? 0
        let duration = obj["duration"] as? Double ?? 0
        let startTs = obj["start_ts"] as? Double
        let endTs = obj["end_ts"] as? Double
        let trigger = obj["trigger"] as? String
        result.append(InboxEntry(ts: ts, startTs: startTs, endTs: endTs, duration: duration, path: path, trigger: trigger))
    }
    return result
}

func readCursor(sessionId: String, inboxPath: String) -> UInt64 {
    let path = cursorFilePath(sessionId: sessionId)
    if let s = try? String(contentsOfFile: path, encoding: .utf8),
       let val = UInt64(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
        let size = currentFileSize(at: inboxPath)
        return val <= size ? val : 0
    }
    let eof = currentFileSize(at: inboxPath)
    writeCursor(sessionId: sessionId, offset: eof)
    return eof
}

func writeCursor(sessionId: String, offset: UInt64) {
    try? "\(offset)\n".write(toFile: cursorFilePath(sessionId: sessionId), atomically: true, encoding: .utf8)
}

func drainNewEntries(inboxPath: String, sessionId: String) -> [String] {
    ensureInboxExists(at: inboxPath)
    let offset = readCursor(sessionId: sessionId, inboxPath: inboxPath)
    let size = currentFileSize(at: inboxPath)
    guard size > offset else { return [] }

    guard let fh = FileHandle(forReadingAtPath: inboxPath) else { return [] }
    defer { try? fh.close() }
    do {
        try fh.seek(toOffset: offset)
        guard let data = try fh.readToEnd(), !data.isEmpty else { return [] }
        guard let lastNewlineIdx = data.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
        let consumedCount = data.distance(from: data.startIndex, to: lastNewlineIdx) + 1
        let slice = data.prefix(consumedCount)
        let newOffset = offset + UInt64(consumedCount)

        guard let text = String(data: slice, encoding: .utf8) else {
            writeCursor(sessionId: sessionId, offset: newOffset)
            return []
        }

        var paths: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if let lineData = rawLine.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
               let p = obj["path"] as? String {
                paths.append(p)
            }
        }
        writeCursor(sessionId: sessionId, offset: newOffset)
        return paths
    } catch {
        return []
    }
}

func runWaitNext(config: Config) {
    ensureInboxExists(at: config.inboxPath)
    let immediate = drainNewEntries(inboxPath: config.inboxPath, sessionId: config.sessionId)
    if !immediate.isEmpty {
        for p in immediate { print(p) }
        fflush(stdout)
        return
    }

    fputs("Waiting for next clip in \(config.inboxPath) (session: \(config.sessionId))...\n", stderr)

    let queue = DispatchQueue(label: "agy-ptt.watcher")
    var finished = false
    let finishWith: ([String]) -> Void = { paths in
        guard !finished else { return }
        finished = true
        for p in paths { print(p) }
        fflush(stdout)
        exit(0)
    }

    let checkNow = {
        let fm = FileManager.default
        if !fm.fileExists(atPath: activeMarkerPath(sessionId: config.sessionId)) {
            if !finished {
                finished = true
                fputs("PTT session \(config.sessionId) deactivated or transferred to another session.\n", stderr)
                exit(0)
            }
            return
        }
        let paths = drainNewEntries(inboxPath: config.inboxPath, sessionId: config.sessionId)
        if !paths.isEmpty { finishWith(paths) }
    }

    let fd = open(config.inboxPath, O_EVTONLY)
    var source: DispatchSourceFileSystemObject?
    if fd >= 0 {
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete],
            queue: queue
        )
        src.setEventHandler { checkNow() }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
    }

    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
    timer.setEventHandler { checkNow() }
    timer.resume()

    if config.timeoutSeconds > 0 {
        queue.asyncAfter(deadline: .now() + config.timeoutSeconds) {
            if !finished {
                fputs("Timed out waiting for voice clip.\n", stderr)
                exit(124)
            }
        }
    }

    withExtendedLifetime((source, timer)) {
        dispatchMain()
    }
}

// MARK: - Ring Buffer Storage (Disk-Backed Rolling 10s Int16 PCM Chunks)

struct RingChunk {
    let url: URL
    let startTs: Double
    let sampleCount: Int
    var endTs: Double { startTs + Double(sampleCount) / kSampleRate }
}

func listRingChunks(ringDir: String) -> [RingChunk] {
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(atPath: ringDir) else { return [] }
    var chunks: [RingChunk] = []
    for name in items where name.hasSuffix(".pcm") {
        let stem = String(name.dropLast(4))
        guard let ms = Int64(stem) else { continue }
        let url = URL(fileURLWithPath: ringDir).appendingPathComponent(name)
        let bytes = Int(currentFileSize(at: url.path))
        let samples = bytes / 2
        if samples > 0 {
            chunks.append(RingChunk(url: url, startTs: Double(ms) / 1000.0, sampleCount: samples))
        }
    }
    return chunks.sorted { $0.startTs < $1.startTs }
}

func readRingSamples(ringDir: String, fromTs: Double, toTs: Double) -> [Int16] {
    guard toTs > fromTs else { return [] }
    let totalSamples = Int(((toTs - fromTs) * kSampleRate).rounded())
    guard totalSamples > 0 else { return [] }

    var output = [Int16](repeating: 0, count: totalSamples)
    let chunks = listRingChunks(ringDir: ringDir)

    for chunk in chunks {
        if chunk.endTs <= fromTs || chunk.startTs >= toTs { continue }
        let overlapStart = max(fromTs, chunk.startTs)
        let overlapEnd = min(toTs, chunk.endTs)
        let srcSampleStart = max(0, Int(((overlapStart - chunk.startTs) * kSampleRate).rounded()))
        let dstSampleStart = max(0, Int(((overlapStart - fromTs) * kSampleRate).rounded()))
        let copyCount = min(
            Int(((overlapEnd - overlapStart) * kSampleRate).rounded()),
            min(chunk.sampleCount - srcSampleStart, totalSamples - dstSampleStart)
        )
        guard copyCount > 0 else { continue }

        guard let fh = FileHandle(forReadingAtPath: chunk.url.path) else { continue }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: UInt64(srcSampleStart * 2))
            if let data = try fh.read(upToCount: copyCount * 2) {
                let actualSamples = min(copyCount, data.count / 2)
                data.withUnsafeBytes { rawBuf in
                    let src = rawBuf.bindMemory(to: Int16.self)
                    for i in 0..<actualSamples {
                        output[dstSampleStart + i] = Int16(littleEndian: src[i])
                    }
                }
            }
        } catch {
            continue
        }
    }
    return output
}

func writeSamplesToAudioFile(samples: [Int16], url: URL, useWav: Bool) throws {
    let dir = url.deletingLastPathComponent().path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

    guard let floatFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: kSampleRate,
        channels: 1,
        interleaved: false
    ) else {
        throw NSError(domain: "agy-ptt", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot create float audio format"])
    }

    let settings: [String: Any]
    if useWav {
        settings = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: kSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
    } else {
        settings = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: kSampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
    }

    let audioFile = try AVAudioFile(
        forWriting: url,
        settings: settings,
        commonFormat: .pcmFormatFloat32,
        interleaved: false
    )

    // Write in 16,000-sample (1s) chunks
    let chunkSize = 16_000
    var offset = 0
    while offset < samples.count {
        let count = min(chunkSize, samples.count - offset)
        guard let buf = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: AVAudioFrameCount(count)) else {
            break
        }
        buf.frameLength = AVAudioFrameCount(count)
        if let ch = buf.floatChannelData?[0] {
            for i in 0..<count {
                ch[i] = Float(samples[offset + i]) / 32768.0
            }
        }
        try audioFile.write(from: buf)
        offset += count
    }
}

func computeFrameRMS(samples: [Int16], frameSize: Int = kSamplesPer100ms) -> [Double] {
    guard !samples.isEmpty else { return [] }
    let frameCount = (samples.count + frameSize - 1) / frameSize
    var rmsList: [Double] = []
    rmsList.reserveCapacity(frameCount)
    for f in 0..<frameCount {
        let start = f * frameSize
        let end = min(samples.count, start + frameSize)
        var sumSq: Double = 0
        for i in start..<end {
            let v = Double(samples[i]) / 32768.0
            sumSq += v * v
        }
        let meanSq = sumSq / Double(max(1, end - start))
        rmsList.append(sqrt(meanSq))
    }
    return rmsList
}

func adaptiveSpeechThreshold(rmsFrames: [Double]) -> Double {
    guard !rmsFrames.isEmpty else { return 0.004 }
    let sorted = rmsFrames.sorted()
    let p15 = sorted[Int(Double(sorted.count - 1) * 0.15)]
    let noiseFloor = min(max(p15, 0.0008), 0.010)
    return max(noiseFloor * 2.6, 0.0032) // floor ~ -49.9 dBFS so soft speech is preserved
}

func trimSpeechBounds(
    samples: [Int16],
    windowStart: Double,
    windowEnd: Double,
    preRoll: Double,
    postRoll: Double
) -> (Double, Double)? {
    let rms = computeFrameRMS(samples: samples)
    guard !rms.isEmpty else { return nil }
    let threshold = adaptiveSpeechThreshold(rmsFrames: rms)

    // Group active frames into speech clusters (merging short pauses <= 3.0s = 30 frames)
    struct Cluster {
        var startFrame: Int
        var endFrame: Int
        var activeFrames: Int
    }
    var clusters: [Cluster] = []
    var cur: Cluster? = nil
    var silentRun = 0

    for (idx, val) in rms.enumerated() {
        if val >= threshold {
            if cur == nil {
                cur = Cluster(startFrame: idx, endFrame: idx, activeFrames: 1)
            } else {
                cur!.endFrame = idx
                cur!.activeFrames += 1
            }
            silentRun = 0
        } else if cur != nil {
            silentRun += 1
            if silentRun > 30 {
                clusters.append(cur!)
                cur = nil
                silentRun = 0
            }
        }
    }
    if let c = cur { clusters.append(c) }
    guard !clusters.isEmpty else { return nil }

    // Filter out isolated short transient clicks/notification dings (< 0.3s active)
    // unless that's the only cluster present.
    let substantive = clusters.filter { $0.activeFrames >= 3 }
    let usable = substantive.isEmpty ? clusters : substantive

    // Keep the trailing speech group: merge clusters separated by <= 12.0s of silence
    // so natural thinking pauses mid-thought stay intact.
    var chosenStart = usable.last!.startFrame
    let chosenEnd = usable.last!.endFrame
    for c in usable.dropLast().reversed() {
        let gapFrames = chosenStart - c.endFrame
        if gapFrames <= 120 {
            chosenStart = c.startFrame
        } else {
            break
        }
    }

    let start = max(windowStart, windowStart + Double(chosenStart) * 0.1 - preRoll)
    let rawEnd = windowStart + Double(chosenEnd + 1) * 0.1
    // If speech ran close to the tap moment, extend right to windowEnd so quiet endings are never clipped
    let end = (windowEnd - rawEnd <= 2.0) ? windowEnd : min(windowEnd, rawEnd + postRoll)
    guard end - start >= 0.25 else { return nil }
    return (start, end)
}

func asciiWaveform(rmsFrames: [Double], width: Int = 28) -> String {
    guard !rmsFrames.isEmpty else { return "" }
    let blocks = Array("._-=+*#")
    let bucketCount = min(width, rmsFrames.count)
    var out = ""
    out.reserveCapacity(bucketCount)
    for b in 0..<bucketCount {
        let lo = b * rmsFrames.count / bucketCount
        let hi = max(lo + 1, (b + 1) * rmsFrames.count / bucketCount)
        var peak = 0.0
        for i in lo..<min(hi, rmsFrames.count) {
            if rmsFrames[i] > peak { peak = rmsFrames[i] }
        }
        // Map dBFS [-58, -15] -> [0, 6]
        let db = peak > 1e-6 ? 20.0 * log10(peak) : -80.0
        let norm = min(max((db + 58.0) / 43.0, 0.0), 1.0)
        let idx = Int((norm * Double(blocks.count - 1)).rounded())
        out.append(blocks[idx])
    }
    return out
}

func formatLocalTime(_ ts: Double) -> String {
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "HH:mm:ss"
    return df.string(from: Date(timeIntervalSince1970: ts))
}

func runTimeline(config: Config) {
    let chunks = listRingChunks(ringDir: config.ringDir)
    guard let newest = chunks.last, let oldest = chunks.first else {
        print("Ring buffer is empty (no chunks in \(config.ringDir)). Start ./agy-ptt --ring first.")
        return
    }
    let windowEnd = newest.endTs
    let windowStart = max(oldest.startTs, windowEnd - config.lastSeconds)
    let samples = readRingSamples(ringDir: config.ringDir, fromTs: windowStart, toTs: windowEnd)
    let rms = computeFrameRMS(samples: samples)
    let threshold = adaptiveSpeechThreshold(rmsFrames: rms)

    // Group active frames (merging silence gaps < 0.7s = 7 frames)
    struct Span { var startFrame: Int; var endFrame: Int }
    var spans: [Span] = []
    var current: Span? = nil
    var silentRun = 0

    for (idx, val) in rms.enumerated() {
        if val >= threshold {
            if current == nil {
                current = Span(startFrame: idx, endFrame: idx)
            } else {
                current!.endFrame = idx
            }
            silentRun = 0
        } else if current != nil {
            silentRun += 1
            if silentRun >= 7 {
                spans.append(current!)
                current = nil
                silentRun = 0
            }
        }
    }
    if let c = current { spans.append(c) }

    let inbox = loadAllInboxEntries(inboxPath: config.inboxPath)
    let bufferDuration = windowEnd - oldest.startTs

    print(String(
        format: "Ring timeline: %@ -> %@ (showing last %.0fs; total buffered: %.0fs, threshold: %.1f dBFS)",
        formatLocalTime(windowStart),
        formatLocalTime(windowEnd),
        windowEnd - windowStart,
        bufferDuration,
        20.0 * log10(max(threshold, 1e-6))
    ))

    if spans.isEmpty {
        print("  (no speech activity detected in this window)")
        return
    }

    for (idx, sp) in spans.enumerated() {
        let sTs = windowStart + Double(sp.startFrame) * 0.1
        let eTs = windowStart + Double(sp.endFrame + 1) * 0.1
        let dur = eTs - sTs
        if dur < 0.25 { continue }

        // Check overlap with committed inbox entries
        var status = "UNMARKED"
        for entry in inbox {
            let es = entry.startTs ?? (entry.ts - entry.duration)
            let ee = entry.endTs ?? entry.ts
            let overlap = min(eTs, ee) - max(sTs, es)
            if overlap > 0.2 {
                let name = (entry.path as NSString).lastPathComponent
                status = "COMMITTED \(name)"
                break
            }
        }

        let sliceRMS = Array(rms[sp.startFrame...min(sp.endFrame, rms.count - 1)])
        let wave = asciiWaveform(rmsFrames: sliceRMS, width: 20).padding(toLength: 20, withPad: " ", startingAt: 0)
        print(String(
            format: "  #%d  %@ - %@  (%4.1fs)  [%.2f..%.2f]  %@  %@",
            idx + 1,
            formatLocalTime(sTs),
            formatLocalTime(eTs),
            dur,
            sTs,
            eTs,
            wave,
            status
        ))
    }
}

// MARK: - Lazy On-Demand Audio Thumbnails (Pluggable ASR: SenseVoice / Paraformer / Apple)

struct AsrResult {
    var text: String
    var lang: String = ""
    var event: String = ""
}

func loadAsrUserConfig() -> [String: String] {
    let path = FileManager.default.homeDirectoryForCurrentUser.path + "/.config/agy-sense/config.json"
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return [:]
    }
    var out: [String: String] = [:]
    for (k, v) in obj {
        if let s = v as? String { out[k] = s }
    }
    return out
}

func resolveSherpaBinary() -> String? {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let candidates = [
        home + "/.local/share/agy-sense/sherpa-onnx/bin/sherpa-onnx-offline",
        "/opt/homebrew/bin/sherpa-onnx-offline",
        "/usr/local/bin/sherpa-onnx-offline",
    ]
    for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
        return c
    }
    return nil
}

func resolveAsrBackend(config: Config) -> (AsrBackend, String) {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let senseDir = home + "/.local/share/agy-sense/models/sense-voice-int8"
    let paraDir = home + "/.local/share/agy-sense/models/paraformer-zh-small"
    let fm = FileManager.default

    var requested = config.asrBackend
    if requested == .auto {
        if let envVal = ProcessInfo.processInfo.environment["AGY_ASR_BACKEND"],
           let b = AsrBackend(rawValue: envVal.lowercased()) {
            requested = b
        } else if let cfgVal = loadAsrUserConfig()["asr_backend"],
                  let b = AsrBackend(rawValue: cfgVal.lowercased()) {
            requested = b
        }
    }

    if requested == .sensevoice {
        let dir = config.asrModelDir.isEmpty ? senseDir : config.asrModelDir
        return (.sensevoice, dir)
    }
    if requested == .paraformer {
        let dir = config.asrModelDir.isEmpty ? paraDir : config.asrModelDir
        return (.paraformer, dir)
    }
    if requested == .apple {
        return (.apple, "")
    }

    // .auto: prefer SenseVoice int8 -> Paraformer-zh-small -> Apple native on-device Speech
    if resolveSherpaBinary() != nil {
        if fm.fileExists(atPath: senseDir + "/model.int8.onnx") {
            return (.sensevoice, senseDir)
        }
        if fm.fileExists(atPath: paraDir + "/model.int8.onnx") {
            return (.paraformer, paraDir)
        }
    }
    return (.apple, "")
}

func transcribeBatchSherpa(
    backend: AsrBackend,
    modelDir: String,
    wavPaths: [String]
) -> [String: AsrResult] {
    guard !wavPaths.isEmpty else { return [:] }
    guard let bin = resolveSherpaBinary() else {
        fputs("❌ sherpa-onnx-offline not found. Run scripts/install-asr.sh sensevoice\n", stderr)
        exit(1)
    }
    let modelPath = modelDir + "/model.int8.onnx"
    let tokensPath = modelDir + "/tokens.txt"
    guard FileManager.default.fileExists(atPath: modelPath),
          FileManager.default.fileExists(atPath: tokensPath) else {
        fputs("❌ ASR model not found in \(modelDir). Run scripts/install-asr.sh \(backend.rawValue)\n", stderr)
        exit(1)
    }

    var args: [String] = [
        "--tokens=\(tokensPath)",
        "--num-threads=6",
    ]
    if backend == .sensevoice {
        args.append("--sense-voice-model=\(modelPath)")
        args.append("--sense-voice-use-itn=1")
    } else {
        args.append("--paraformer=\(modelPath)")
    }
    args.append(contentsOf: wavPaths)

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: bin)
    proc.arguments = args
    var env = ProcessInfo.processInfo.environment
    let libDir = ((bin as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent + "/lib"
    env["DYLD_LIBRARY_PATH"] = libDir + (env["DYLD_LIBRARY_PATH"].map { ":\($0)" } ?? "")
    proc.environment = env

    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    do {
        try proc.run()
        // Drain both pipes concurrently so neither buffer blocks
        var outData = Data()
        let g = DispatchGroup()
        g.enter()
        DispatchQueue.global().async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            g.leave()
        }
        _ = errPipe.fileHandleForReading.readDataToEndOfFile()
        g.wait()
        proc.waitUntilExit()

        let output = String(data: outData, encoding: .utf8) ?? ""
        // sherpa-onnx-offline writes one JSON result line to stdout per input wav in exact order
        var results: [String: AsrResult] = [:]
        var jsonLines: [String] = []
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("{") && line.hasSuffix("}") {
                jsonLines.append(line)
            }
        }
        for (idx, line) in jsonLines.enumerated() where idx < wavPaths.count {
            if let data = line.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let text = (obj["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let lang = (obj["lang"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let ev = (obj["event"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                results[wavPaths[idx]] = AsrResult(text: text, lang: lang, event: ev)
            }
        }
        return results
    } catch {
        fputs("❌ Failed to run sherpa-onnx-offline: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

func transcribeBatchApple(localeId: String, wavPaths: [String]) -> [String: AsrResult] {
    guard let rec = SFSpeechRecognizer(locale: Locale(identifier: localeId)), rec.isAvailable else {
        fputs("❌ Apple SFSpeechRecognizer unavailable for \(localeId).\n", stderr)
        exit(1)
    }
    if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
        let sem = DispatchSemaphore(value: 0)
        SFSpeechRecognizer.requestAuthorization { _ in sem.signal() }
        _ = sem.wait(timeout: .now() + 10.0)
    }
    guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
        fputs("❌ Apple Speech Recognition permission not granted (System Settings -> Privacy & Security -> Speech Recognition).\n", stderr)
        exit(2)
    }

    var results: [String: AsrResult] = [:]
    for wav in wavPaths {
        let req = SFSpeechURLRecognitionRequest(url: URL(fileURLWithPath: wav))
        req.requiresOnDeviceRecognition = rec.supportsOnDeviceRecognition
        req.shouldReportPartialResults = false
        let sem = DispatchSemaphore(value: 0)
        var text = ""
        rec.recognitionTask(with: req) { res, err in
            if err != nil {
                sem.signal()
                return
            }
            if let r = res, r.isFinal {
                text = r.bestTranscription.formattedString
                sem.signal()
            }
        }
        _ = sem.wait(timeout: .now() + 15.0)
        results[wav] = AsrResult(text: text, lang: localeId, event: "")
    }
    return results
}

func writeRIFFWav16kMono(samples: [Int16], path: String) throws {
    let dataSize = UInt32(samples.count * 2)
    let riffSize = UInt32(36) + dataSize
    var header = Data(capacity: 44 + Int(dataSize))
    func appendLE<T: FixedWidthInteger>(_ v: T) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
    }
    header.append(contentsOf: "RIFF".utf8)
    appendLE(riffSize)
    header.append(contentsOf: "WAVEfmt ".utf8)
    appendLE(UInt32(16))        // PCM fmt chunk size
    appendLE(UInt16(1))         // AudioFormat = PCM
    appendLE(UInt16(1))         // Channels = 1
    appendLE(UInt32(16_000))    // SampleRate = 16000
    appendLE(UInt32(32_000))    // ByteRate = 16000 * 2
    appendLE(UInt16(2))         // BlockAlign = 2
    appendLE(UInt16(16))        // BitsPerSample = 16
    header.append(contentsOf: "data".utf8)
    appendLE(dataSize)
    samples.withUnsafeBufferPointer { buf in
        header.append(UnsafeBufferPointer(
            start: UnsafeRawPointer(buf.baseAddress!).assumingMemoryBound(to: UInt8.self),
            count: samples.count * 2
        ))
    }
    try header.write(to: URL(fileURLWithPath: path))
}

func runThumbnail(config: Config) {
    let t0 = Date()
    let chunks = listRingChunks(ringDir: config.ringDir)
    guard let newest = chunks.last, let oldest = chunks.first else {
        print("Ring buffer is empty (no chunks in \(config.ringDir)).")
        return
    }
    let windowEnd = newest.endTs
    let windowStart = max(oldest.startTs, windowEnd - config.lastSeconds)
    let samples = readRingSamples(ringDir: config.ringDir, fromTs: windowStart, toTs: windowEnd)
    let rms = computeFrameRMS(samples: samples)
    let threshold = adaptiveSpeechThreshold(rmsFrames: rms)

    // Cluster into coherent speech episodes (merge pauses <= 3.5s = 35 frames)
    struct Episode { var startFrame: Int; var endFrame: Int; var activeFrames: Int }
    var episodes: [Episode] = []
    var cur: Episode? = nil
    var silentRun = 0

    for (idx, val) in rms.enumerated() {
        if val >= threshold {
            if cur == nil {
                cur = Episode(startFrame: idx, endFrame: idx, activeFrames: 1)
            } else {
                cur!.endFrame = idx
                cur!.activeFrames += 1
            }
            silentRun = 0
        } else if cur != nil {
            silentRun += 1
            if silentRun >= 35 {
                episodes.append(cur!)
                cur = nil
                silentRun = 0
            }
        }
    }
    if let c = cur { episodes.append(c) }
    let usable = episodes.filter { $0.activeFrames >= 8 }

    let (backend, modelDir) = resolveAsrBackend(config: config)
    if usable.isEmpty {
        print("Audio thumbnails: \(formatLocalTime(windowStart)) -> \(formatLocalTime(windowEnd)) (backend: \(backend.rawValue), no speech detected)")
        return
    }

    // Write temporary 16kHz WAV sub-chunks (<= 25s each so SenseVoice stays within optimal window)
    struct SubChunk { let epIdx: Int; let wavPath: String }
    var subChunks: [SubChunk] = []
    var epTimes: [(Double, Double)] = []
    let pid = getpid()

    for (epIdx, ep) in usable.enumerated() {
        let sTs = max(windowStart, windowStart + Double(ep.startFrame) * 0.1 - 0.35)
        let eTs = min(windowEnd, windowStart + Double(ep.endFrame + 1) * 0.1 + 0.35)
        epTimes.append((sTs, eTs))

        var cursor = sTs
        var part = 0
        while cursor < eTs {
            let chunkEnd = min(eTs, cursor + 25.0)
            if chunkEnd - cursor < 0.35 { break }
            let loSample = max(0, Int(((cursor - windowStart) * kSampleRate).rounded()))
            let hiSample = min(samples.count, Int(((chunkEnd - windowStart) * kSampleRate).rounded()))
            if hiSample > loSample {
                let slice = Array(samples[loSample..<hiSample])
                let wavPath = "/tmp/agy-thumb-\(pid)-\(epIdx)-\(part).wav"
                try? writeRIFFWav16kMono(samples: slice, path: wavPath)
                subChunks.append(SubChunk(epIdx: epIdx, wavPath: wavPath))
            }
            cursor = chunkEnd
            part += 1
        }
    }
    defer {
        for sc in subChunks { try? FileManager.default.removeItem(atPath: sc.wavPath) }
    }

    let wavPaths = subChunks.map { $0.wavPath }
    let rawResults: [String: AsrResult]
    switch backend {
    case .sensevoice, .paraformer:
        rawResults = transcribeBatchSherpa(backend: backend, modelDir: modelDir, wavPaths: wavPaths)
    case .apple, .auto:
        let locale = loadAsrUserConfig()["asr_locale"] ?? config.asrLocale
        rawResults = transcribeBatchApple(localeId: locale, wavPaths: wavPaths)
    }

    // Reassemble per-episode thumbnails
    var epTexts = Array(repeating: [String](), count: usable.count)
    var epTags = Array(repeating: Set<String>(), count: usable.count)
    for sc in subChunks {
        if let r = rawResults[sc.wavPath] {
            if !r.text.isEmpty { epTexts[sc.epIdx].append(r.text) }
            if !r.event.isEmpty && r.event != "<|Speech|>" && r.event != "<|Event_UNK|>" {
                epTags[sc.epIdx].insert(r.event.replacingOccurrences(of: "<|", with: "").replacingOccurrences(of: "|>", with: ""))
            }
        }
    }

    let inbox = loadAllInboxEntries(inboxPath: config.inboxPath)
    let elapsed = Date().timeIntervalSince(t0)
    print(String(
        format: "Audio thumbnails: %@ -> %@ (backend: %@, %d episodes, %.2fs total)",
        formatLocalTime(windowStart), formatLocalTime(windowEnd), backend.rawValue, usable.count, elapsed
    ))

    for (idx, (sTs, eTs)) in epTimes.enumerated() {
        var status = "UNMARKED"
        for entry in inbox {
            let es = entry.startTs ?? (entry.ts - entry.duration)
            let ee = entry.endTs ?? entry.ts
            if min(eTs, ee) - max(sTs, es) > 0.4 {
                status = "COMMITTED"
                break
            }
        }
        let tagStr = epTags[idx].isEmpty ? "" : "[\(epTags[idx].sorted().joined(separator: ","))] "
        let joined = epTexts[idx].joined(separator: " ")
        let preview = joined.isEmpty ? "(non-speech / quiet)" : joined
        let paddedStatus = status.padding(toLength: 9, withPad: " ", startingAt: 0)
        print(String(
            format: "  #%d  %@ - %@ (%4.1fs) [%.1f..%.1f] %@ %@%@",
            idx + 1, formatLocalTime(sTs), formatLocalTime(eTs), eTs - sTs, sTs, eTs,
            paddedStatus, tagStr, preview
        ))
    }
}

func runSlice(config: Config) {
    let chunks = listRingChunks(ringDir: config.ringDir)
    guard let newest = chunks.last, let oldest = chunks.first else {
        fputs("❌ Ring buffer is empty.\n", stderr)
        exit(1)
    }
    let toTs = min(config.toTs ?? newest.endTs, newest.endTs)
    let fromTs = max(config.fromTs ?? (toTs - config.lastSeconds), oldest.startTs)
    guard toTs > fromTs else {
        fputs("❌ Invalid slice range: from=\(fromTs) to=\(toTs)\n", stderr)
        exit(1)
    }

    let samples = readRingSamples(ringDir: config.ringDir, fromTs: fromTs, toTs: toTs)
    let ext = config.useWav ? "wav" : "m4a"
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "yyyyMMdd-HHmmss-SSS"
    let filename = "slice-\(df.string(from: Date(timeIntervalSince1970: fromTs))).\(ext)"
    let outURL = URL(fileURLWithPath: config.outputDir).appendingPathComponent(filename)

    do {
        try writeSamplesToAudioFile(samples: samples, url: outURL, useWav: config.useWav)
        print(outURL.path)
    } catch {
        fputs("❌ Failed to write slice: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

func runExpand(config: Config) {
    let entries = loadAllInboxEntries(inboxPath: clipsMetaPath(outputDir: config.outputDir))
        + loadAllInboxEntries(inboxPath: config.inboxPath)
    let targetName = (config.expandClip as NSString).lastPathComponent
    guard let match = entries.last(where: { $0.path == config.expandClip || ($0.path as NSString).lastPathComponent == targetName }) else {
        fputs("❌ Clip not found in metadata: \(config.expandClip)\n", stderr)
        exit(1)
    }
    let baseStart = match.startTs ?? (match.ts - match.duration)
    let baseEnd = match.endTs ?? match.ts
    var sliceCfg = config
    sliceCfg.fromTs = baseStart - config.expandBefore
    sliceCfg.toTs = baseEnd + config.expandAfter
    runSlice(config: sliceCfg)
}

// MARK: - Continuous Ring Buffer Engine (AVAudioEngine)

final class RingRecorderDaemon {
    let config: Config
    private let engine = AVAudioEngine()
    private let writeQueue = DispatchQueue(label: "agy-ptt.ring-writer")
    private var currentHandle: FileHandle?
    private var currentChunkSamples: Int = 0
    private var lastCommitTs: Double = Date().timeIntervalSince1970
    private var pressTs: Double? = nil

    private let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return df
    }()

    init(config: Config) {
        self.config = config
        try? FileManager.default.createDirectory(atPath: config.outputDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: config.ringDir, withIntermediateDirectories: true)
        ensureInboxExists(at: config.inboxPath)
    }

    func startEngine() throws {
        let input = engine.inputNode
        let hwFormat = input.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0 else {
            throw NSError(domain: "agy-ptt", code: 2, userInfo: [NSLocalizedDescriptionKey: "No active audio input device"])
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: kSampleRate,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            throw NSError(domain: "agy-ptt", code: 3, userInfo: [NSLocalizedDescriptionKey: "Cannot create AVAudioConverter"])
        }

        let ratio = kSampleRate / hwFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buffer, _ in
            guard let self = self else { return }
            let outCap = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return }

            var provided = false
            var convError: NSError?
            let status = converter.convert(to: outBuf, error: &convError) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return buffer
            }

            guard status != .error, outBuf.frameLength > 0, let int16Ptr = outBuf.int16ChannelData?[0] else {
                return
            }

            let count = Int(outBuf.frameLength)
            let data = Data(bytes: int16Ptr, count: count * 2)
            let chunkTs = Date().timeIntervalSince1970 - Double(count) / kSampleRate
            self.writeQueue.async {
                self.appendPCM(data: data, sampleCount: count, startTs: chunkTs)
            }
        }

        engine.prepare()
        try engine.start()
        lastCommitTs = Date().timeIntervalSince1970
    }

    private func openNewChunk(startTs: Double) {
        try? currentHandle?.close()
        currentHandle = nil
        currentChunkSamples = 0

        let ms = Int64((startTs * 1000.0).rounded())
        let path = (config.ringDir as NSString).appendingPathComponent("\(ms).pcm")
        FileManager.default.createFile(atPath: path, contents: Data())
        currentHandle = FileHandle(forWritingAtPath: path)
        pruneOldChunks()
    }

    private func pruneOldChunks() {
        let maxChunks = max(6, config.ringMinutes * Int(60.0 / kChunkSeconds))
        let chunks = listRingChunks(ringDir: config.ringDir)
        if chunks.count > maxChunks {
            for old in chunks.prefix(chunks.count - maxChunks) {
                try? FileManager.default.removeItem(at: old.url)
            }
        }
    }

    private func appendPCM(data: Data, sampleCount: Int, startTs: Double) {
        if currentHandle == nil || currentChunkSamples >= kSamplesPerChunk {
            openNewChunk(startTs: startTs)
        }
        guard let fh = currentHandle else { return }
        _ = try? fh.seekToEnd()
        try? fh.write(contentsOf: data)
        currentChunkSamples += sampleCount
    }

    func handleKeyDown() {
        let now = Date().timeIntervalSince1970
        writeQueue.async {
            self.pressTs = now
        }
    }

    func cancelKeyDown() {
        writeQueue.async {
            self.pressTs = nil
        }
    }

    func handleKeyUp() {
        let releaseTs = Date().timeIntervalSince1970
        // Wait 180ms so the tail of the last syllable flushes into the ring buffer
        writeQueue.asyncAfter(deadline: .now() + .milliseconds(180)) {
            let pressedAt = self.pressTs ?? releaseTs
            self.pressTs = nil
            let holdDuration = releaseTs - pressedAt
            let isTap = holdDuration < self.config.tapThreshold

            let commitStart: Double
            let commitEnd: Double
            let triggerName: String

            if isTap {
                // Tap-to-Commit ("Voice Enter"): grab speech since last commit, auto-trim silence
                triggerName = "tap"
                let windowEnd = releaseTs + 0.15
                let windowStart = max(self.lastCommitTs, windowEnd - self.config.maxCommitLookback)
                let rawSamples = readRingSamples(ringDir: self.config.ringDir, fromTs: windowStart, toTs: windowEnd)
                guard let (s, e) = trimSpeechBounds(
                    samples: rawSamples,
                    windowStart: windowStart,
                    windowEnd: windowEnd,
                    preRoll: self.config.preRoll,
                    postRoll: self.config.postRoll
                ) else {
                    playSound("Basso", silent: self.config.silent)
                    print("⚠️  Tap commit: no speech detected since last commit")
                    fflush(stdout)
                    return
                }
                commitStart = s
                commitEnd = e
            } else {
                // Hold-to-Talk: exact span with automatic pre-roll & post-roll
                triggerName = "hold"
                commitStart = pressedAt - self.config.preRoll
                commitEnd = releaseTs + self.config.postRoll
            }

            let samples = readRingSamples(ringDir: self.config.ringDir, fromTs: commitStart, toTs: commitEnd)
            let duration = Double(samples.count) / kSampleRate
            guard duration >= 0.25 else {
                playSound("Basso", silent: self.config.silent)
                return
            }

            let ext = self.config.useWav ? "wav" : "m4a"
            let filename = "\(self.dateFormatter.string(from: Date(timeIntervalSince1970: commitStart))).\(ext)"
            let outURL = URL(fileURLWithPath: self.config.outputDir).appendingPathComponent(filename)

            do {
                try writeSamplesToAudioFile(samples: samples, url: outURL, useWav: self.config.useWav)
                // Advance past the Pop feedback sound so the next tap doesn't include it
                self.lastCommitTs = releaseTs + 0.55
                playSound("Pop", silent: self.config.silent)
                pruneOldClips(outputDir: self.config.outputDir)
                let sizeKB = Int(currentFileSize(at: outURL.path)) / 1024
                appendInboxEntry(
                    inboxPath: clipsMetaPath(outputDir: self.config.outputDir),
                    audioPath: outURL.path,
                    duration: duration,
                    startTs: commitStart,
                    endTs: commitEnd,
                    trigger: triggerName
                )

                let shouldPaste = self.config.ringForcePaste || (self.config.smartPaste && shouldSmartPasteNow())
                if shouldPaste {
                    let payload = "\(self.config.prefix)\(outURL.path)"
                    if AXIsProcessTrusted() {
                        pasteWithClipboardRestore(payload, submitMode: self.config.submitMode)
                        let submitLabel: String
                        switch self.config.submitMode {
                        case .none: submitLabel = "pasted"
                        case .enter: submitLabel = "pasted + Return"
                        case .cmdEnter: submitLabel = "pasted + Cmd+Return"
                        }
                        print(String(
                            format: "✅ [%@] %.1fs (%d KB) -> %@ [%@]",
                            triggerName,
                            duration,
                            sizeKB,
                            outURL.lastPathComponent,
                            submitLabel
                        ))
                    } else {
                        copyToClipboard(payload)
                        print(String(
                            format: "✅ [%@] %.1fs (%d KB) -> %@ [copied; grant Accessibility for auto-paste]",
                            triggerName,
                            duration,
                            sizeKB,
                            outURL.lastPathComponent
                        ))
                    }
                    fflush(stdout)
                } else {
                    appendInboxEntry(
                        inboxPath: self.config.inboxPath,
                        audioPath: outURL.path,
                        duration: duration,
                        startTs: commitStart,
                        endTs: commitEnd,
                        trigger: triggerName
                    )
                    print(String(
                        format: "✅ [%@] %.1fs (%d KB) -> %@ [queued to inbox]",
                        triggerName,
                        duration,
                        sizeKB,
                        outURL.lastPathComponent
                    ))
                    fflush(stdout)
                }
            } catch {
                playSound("Basso", silent: self.config.silent)
                fputs("❌ Failed to save clip: \(error.localizedDescription)\n", stderr)
            }
        }
    }
}

// MARK: - Feedback & Paste Helpers

func playSound(_ name: String, silent: Bool) {
    guard !silent else { return }
    DispatchQueue.main.async {
        NSSound(named: NSSound.Name(name))?.play()
    }
}

func copyToClipboard(_ text: String) {
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(text, forType: .string)
}

func sendKey(keyCode: CGKeyCode, flags: CGEventFlags = []) {
    guard let src = CGEventSource(stateID: .privateState) else { return }
    guard
        let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
        let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
    else { return }
    down.flags = flags
    up.flags = flags
    down.post(tap: .cgSessionEventTap)
    up.post(tap: .cgSessionEventTap)
}

let kBrowserBundlePrefixes: [String] = [
    "com.google.Chrome",
    "com.apple.Safari",
    "company.thebrowser.Browser",
    "company.thebrowser.dia",
    "org.mozilla.firefox",
    "app.zen-browser",
    "com.brave.Browser",
    "com.microsoft.edgemac",
    "com.kagi.kagimacOS",
    "com.operasoftware.Opera",
    "com.vivaldi.Vivaldi",
    "ai.perplexity.comet",
]

func frontmostAppIsBrowserOrInbox() -> Bool {
    var result = false
    let check = {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let bid = app.bundleIdentifier ?? ""
        let name = (app.localizedName ?? "").lowercased()
        if name.contains("plannotator") || bid.lowercased().contains("plannotator") {
            result = true
            return
        }
        for prefix in kBrowserBundlePrefixes {
            if bid.hasPrefix(prefix) {
                result = true
                return
            }
        }
    }
    if Thread.isMainThread {
        check()
    } else {
        DispatchQueue.main.sync(execute: check)
    }
    return result
}

func hasActiveSessionOwner() -> Bool {
    guard let owner = readCurrentOwner() else { return false }
    return FileManager.default.fileExists(atPath: activeMarkerPath(sessionId: owner))
}

func shouldSmartPasteNow() -> Bool {
    // When an active Antigravity session owns voice focus, ALWAYS route to inbox.jsonl
    // so browsing Chrome / Plannotator Inbox never hijacks voice input.
    if hasActiveSessionOwner() { return false }
    return true
}

func pasteWithClipboardRestore(_ text: String, submitMode: SubmitMode) {
    DispatchQueue.main.async {
        let pb = NSPasteboard.general
        let previousString = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(text, forType: .string)
        let savedChangeCount = pb.changeCount

        DispatchQueue.global(qos: .userInteractive).async {
            usleep(50_000)
            sendKey(keyCode: 9, flags: .maskCommand)
            switch submitMode {
            case .none:
                break
            case .enter:
                usleep(140_000)
                sendKey(keyCode: 36)
            case .cmdEnter:
                usleep(140_000)
                sendKey(keyCode: 36, flags: .maskCommand)
            }
            usleep(250_000)
            if let prev = previousString {
                DispatchQueue.main.async {
                    if pb.changeCount == savedChangeCount {
                        pb.clearContents()
                        pb.setString(prev, forType: .string)
                    }
                }
            }
        }
    }
}

func pasteAndOptionallySend(sendReturn: Bool) {
    usleep(50_000)
    sendKey(keyCode: 9, flags: .maskCommand)
    if sendReturn {
        usleep(140_000)
        sendKey(keyCode: 36)
    }
}

// MARK: - On-Demand Recorder (--daemon / --once / --paste / --tui)

final class Recorder {
    let config: Config
    private var audioRecorder: AVAudioRecorder?
    private var currentURL: URL?
    private var startedAt: Date?
    private(set) var isRecording = false

    private let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return df
    }()

    init(config: Config) {
        self.config = config
        try? FileManager.default.createDirectory(atPath: config.outputDir, withIntermediateDirectories: true)
    }

    func start() {
        guard !isRecording else { return }

        let ext = config.useWav ? "wav" : "m4a"
        let filename = "\(dateFormatter.string(from: Date())).\(ext)"
        let url = URL(fileURLWithPath: config.outputDir).appendingPathComponent(filename)

        let settings: [String: Any]
        if config.useWav {
            settings = [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
        } else {
            settings = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 32_000,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
        }

        do {
            let rec = try AVAudioRecorder(url: url, settings: settings)
            rec.prepareToRecord()
            playSound("Tink", silent: config.silent)
            if !config.silent { usleep(90_000) }
            guard rec.record() else {
                fputs("❌ Failed to start recording (check Microphone permission).\n", stderr)
                return
            }
            audioRecorder = rec
            currentURL = url
            startedAt = Date()
            isRecording = true
            if config.mode != .once {
                print("🎙️  Recording... ", terminator: "")
                fflush(stdout)
            }
        } catch {
            fputs("❌ Recorder error: \(error.localizedDescription)\n", stderr)
        }
    }

    func stop() {
        guard isRecording, let rec = audioRecorder, let url = currentURL else { return }
        let now = Date()
        let start = startedAt ?? now
        let elapsed = now.timeIntervalSince(start)
        rec.stop()
        audioRecorder = nil
        isRecording = false

        if elapsed < config.minDuration {
            try? FileManager.default.removeItem(at: url)
            playSound("Basso", silent: config.silent)
            if config.mode != .once {
                print(String(format: "discarded (%.2fs < %.2fs)", elapsed, config.minDuration))
                fflush(stdout)
            }
            return
        }

        playSound("Pop", silent: config.silent)
        let sizeKB = Int(currentFileSize(at: url.path)) / 1024

        switch config.mode {
        case .daemon:
            appendInboxEntry(
                inboxPath: config.inboxPath,
                audioPath: url.path,
                duration: elapsed,
                startTs: start.timeIntervalSince1970,
                endTs: now.timeIntervalSince1970,
                trigger: "hold"
            )
            print(String(format: "✅ %.1fs (%d KB) -> %@ [queued to inbox]", elapsed, sizeKB, url.lastPathComponent))
            fflush(stdout)
        case .once:
            if !config.silent { usleep(150_000) }
            print(url.path)
            fflush(stdout)
            CFRunLoopStop(CFRunLoopGetMain())
        case .paste:
            let payload = "\(config.prefix)\(url.path)"
            copyToClipboard(payload)
            if config.autoPaste && AXIsProcessTrusted() {
                pasteAndOptionallySend(sendReturn: config.autoSend)
                let action = config.autoSend ? "pasted & sent" : "pasted"
                print(String(format: "✅ %.1fs (%d KB) -> %@ [%@]", elapsed, sizeKB, url.lastPathComponent, action))
            } else {
                print(String(format: "✅ %.1fs (%d KB) -> copied: %@", elapsed, sizeKB, payload))
            }
            fflush(stdout)
        case .tui:
            let payload = "\(config.prefix)\(url.path)"
            copyToClipboard(payload)
            print(String(format: "✅ %.1fs (%d KB) -> copied: %@", elapsed, sizeKB, payload))
            fflush(stdout)
        default:
            break
        }
    }
}

// MARK: - Terminal TUI Mode

func runTUIMode(recorder: Recorder) {
    print("🎧 agy-ptt (terminal mode)")
    print("   Clips:  \(recorder.config.outputDir)")
    print("   Press [Enter] to start/stop recording, or type 'q' + [Enter] to quit.\n")

    while true {
        print("Ready > ", terminator: "")
        fflush(stdout)
        guard let line = readLine() else { break }
        if line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "q" { break }
        recorder.start()
        print("(press Enter to stop) ", terminator: "")
        fflush(stdout)
        _ = readLine()
        recorder.stop()
    }
}

// MARK: - Global Event Tap (Shared by --ring, --daemon, --once, --paste)

var globalRecorder: Recorder?
var globalRingDaemon: RingRecorderDaemon?
var globalKey: TriggerKey = .rightCommand
var globalEventTap: CFMachPort?
let audioQueue = DispatchQueue(label: "agy-ptt.audio")
var keyIsDown = false
var keyComboCancelled = false

func eventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = globalEventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        return Unmanaged.passUnretained(event)
    }

    // If any regular key is pressed while holding the trigger modifier (e.g., Right Cmd + C/V),
    // treat it as a shortcut and cancel voice triggering cleanly.
    if type == .keyDown {
        if keyIsDown {
            keyComboCancelled = true
        }
        return Unmanaged.passUnretained(event)
    }

    guard type == .flagsChanged else {
        return Unmanaged.passUnretained(event)
    }

    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    if keyCode == globalKey.keyCode {
        let pressed = event.flags.contains(globalKey.flagMask)
        if pressed && !keyIsDown {
            keyIsDown = true
            keyComboCancelled = false
            if let ring = globalRingDaemon {
                ring.handleKeyDown()
            } else if let rec = globalRecorder {
                audioQueue.async { rec.start() }
            }
        } else if !pressed && keyIsDown {
            keyIsDown = false
            let cancelled = keyComboCancelled
            keyComboCancelled = false
            if cancelled {
                if let ring = globalRingDaemon {
                    ring.cancelKeyDown()
                }
                return Unmanaged.passUnretained(event)
            }
            if let ring = globalRingDaemon {
                ring.handleKeyUp()
            } else if let rec = globalRecorder {
                audioQueue.async { rec.stop() }
            }
        }
    }
    return Unmanaged.passUnretained(event)
}

func ensureMicPermission() {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .denied, .restricted:
        fputs("❌ Microphone access denied. Enable it for your terminal in System Settings -> Privacy & Security -> Microphone.\n", stderr)
        exit(1)
    case .notDetermined:
        let sem = DispatchSemaphore(value: 0)
        var granted = false
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            granted = ok
            sem.signal()
        }
        sem.wait()
        if !granted {
            fputs("❌ Microphone permission was not granted.\n", stderr)
            exit(1)
        }
    case .authorized:
        break
    @unknown default:
        break
    }
}

func installEventTap(for key: TriggerKey) -> CFMachPort? {
    globalKey = key
    let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        | CGEventMask(1 << CGEventType.keyDown.rawValue)
    let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .listenOnly,
        eventsOfInterest: mask,
        callback: eventTapCallback,
        userInfo: nil
    )
    if let tap {
        globalEventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }
    return tap
}

func runRingMode(config: Config) {
    ensureMicPermission()
    if let oldPid = readDaemonPid(), oldPid != getpid() {
        kill(oldPid, SIGTERM)
        usleep(150_000)
    }
    writeDaemonPid()
    let daemon = RingRecorderDaemon(config: config)
    do {
        try daemon.startEngine()
    } catch {
        fputs("❌ Failed to start ring audio engine: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
    globalRingDaemon = daemon

    guard installEventTap(for: config.key) != nil else {
        fputs("❌ Cannot create CGEventTap (grant Input Monitoring / Accessibility permission).\n", stderr)
        exit(2)
    }

    print("🎧 agy-ptt (continuous ring buffer + tap-to-commit)")
    print("   Tap \(config.key.label) (<0.4s):   Voice Enter — commit speech since last tap (auto-trimmed + 0.45s pre-roll)")
    print("   Hold \(config.key.label) (≥0.4s):  Exact hold span (+ 0.45s pre-roll / 0.25s post-roll)")
    if config.ringForcePaste {
        print("   Delivery:   Always paste \"\(config.prefix)<path>\" into focused box (restores clipboard)")
    } else if config.smartPaste {
        print("   Delivery:   Smart — inbox.jsonl in terminal session; auto-paste \"\(config.prefix)<path>\" in browser / Plannotator Inbox")
    } else {
        print("   Delivery:   Inbox queue only (\(config.inboxPath))")
    }
    print("   Ring cap:   \(config.ringMinutes) min (~\(config.ringMinutes * 2) MB max) in \(config.ringDir)")
    print("   Ctrl+C to quit.\n")
    fflush(stdout)
    CFRunLoopRun()
}

func runGlobalPTT(recorder: Recorder) {
    ensureMicPermission()
    globalRecorder = recorder

    guard installEventTap(for: recorder.config.key) != nil else {
        if recorder.config.mode == .once || recorder.config.mode == .daemon {
            fputs("❌ Cannot create CGEventTap (grant Input Monitoring / Accessibility permission).\n", stderr)
            exit(2)
        }
        print("⚠️  无法监听全局快捷键，切换为终端模式（按 Enter 录音/停止）：\n")
        runTUIMode(recorder: recorder)
        return
    }

    if recorder.config.mode == .once {
        fputs("Listening once (hold \(recorder.config.key.label) to talk)...\n", stderr)
        if recorder.config.timeoutSeconds > 0 {
            let deadline = DispatchTime.now() + recorder.config.timeoutSeconds
            DispatchQueue.global().asyncAfter(deadline: deadline) {
                if !recorder.isRecording {
                    fputs("Timed out waiting for voice input.\n", stderr)
                    exit(124)
                }
            }
        }
        CFRunLoopRun()
        return
    }

    if recorder.config.mode == .daemon {
        if let oldPid = readDaemonPid(), oldPid != getpid() {
            kill(oldPid, SIGTERM)
            usleep(150_000)
        }
        writeDaemonPid()
        ensureInboxExists(at: recorder.config.inboxPath)
        print("🎧 agy-ptt (on-demand inbox daemon)")
        print("   Trigger:    Hold \(recorder.config.key.label) to talk, release to queue")
        print("   Clips:      \(recorder.config.outputDir)")
        print("   Inbox:      \(recorder.config.inboxPath)")
        print("   Ctrl+C to quit.\n")
        fflush(stdout)
        CFRunLoopRun()
        return
    }

    let axOK = AXIsProcessTrusted()
    print("🎧 agy-ptt (paste push-to-talk)")
    print("   Trigger:    Hold \(recorder.config.key.label) to talk, release to stop")
    print("   Clips:      \(recorder.config.outputDir)")
    print("   Action:     \(axOK && recorder.config.autoPaste ? "Auto-paste" : "Copy to clipboard")")
    print("   Ctrl+C to quit.\n")
    fflush(stdout)
    CFRunLoopRun()
}

// MARK: - Main

let config = parseArgs()

switch config.mode {
case .initSession:
    ensureInboxExists(at: config.inboxPath)
    clearAllActiveMarkers(except: config.sessionId)
    let eof = currentFileSize(at: config.inboxPath)
    writeCursor(sessionId: config.sessionId, offset: eof)
    try? "\(config.sessionId)\n".write(toFile: kOwnerFilePath, atomically: true, encoding: .utf8)
    try? "\(Date().timeIntervalSince1970)\n".write(
        toFile: activeMarkerPath(sessionId: config.sessionId),
        atomically: true,
        encoding: .utf8
    )
    print("Initialized PTT session \(config.sessionId) (sole owner, inbox offset \(eof))")
case .stopSession:
    try? FileManager.default.removeItem(atPath: activeMarkerPath(sessionId: config.sessionId))
    try? FileManager.default.removeItem(atPath: cursorFilePath(sessionId: config.sessionId))
    if readCurrentOwner() == config.sessionId {
        try? FileManager.default.removeItem(atPath: kOwnerFilePath)
    }
    print("Stopped PTT session \(config.sessionId)")
case .stopDaemon:
    if let pid = readDaemonPid() {
        kill(pid, SIGTERM)
        try? FileManager.default.removeItem(atPath: kDaemonPidPath)
        print("Stopped daemon (pid \(pid))")
    } else {
        print("No agy-ptt daemon running")
    }
case .status:
    let pidText = readDaemonPid().map { "running (pid \($0))" } ?? "stopped"
    let owner = readCurrentOwner() ?? "(none)"
    let chunks = listRingChunks(ringDir: config.ringDir)
    let ringSec = chunks.reduce(0.0) { $0 + Double($1.sampleCount) / kSampleRate }
    let ringMB = Double(chunks.reduce(0) { $0 + $1.sampleCount * 2 }) / (1024.0 * 1024.0)
    let inboxCount = loadAllInboxEntries(inboxPath: config.inboxPath).count
    print("Daemon:       \(pidText)")
    print("Active owner: \(owner)")
    print(String(format: "Ring buffer:  %.0fs (%.1f MB, %d chunks)", ringSec, ringMB, chunks.count))
    print("Inbox clips:  \(inboxCount)")
case .timeline:
    runTimeline(config: config)
case .thumbnail:
    runThumbnail(config: config)
case .slice:
    runSlice(config: config)
case .expand:
    runExpand(config: config)
case .waitNext:
    runWaitNext(config: config)
case .tui:
    _ = NSApplication.shared
    ensureMicPermission()
    runTUIMode(recorder: Recorder(config: config))
case .ring:
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    runRingMode(config: config)
case .daemon, .once, .paste:
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    runGlobalPTT(recorder: Recorder(config: config))
}
