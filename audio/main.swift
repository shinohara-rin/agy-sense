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

// MARK: - Default Paths & Hotkey Config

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

let kNormalizedModifierMask: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

func modifierFlagMask(for keyCode: Int64) -> CGEventFlags? {
    switch keyCode {
    case 54, 55: return .maskCommand
    case 56, 60: return .maskShift
    case 58, 61: return .maskAlternate
    case 59, 62: return .maskControl
    case 63: return .maskSecondaryFn
    default: return nil
    }
}

struct CustomHotkey: Equatable {
    var keyCode: Int64
    var modifiers: UInt64
    var isModifierOnly: Bool
    var label: String

    static let defaultRightCommand = CustomHotkey(
        keyCode: 54,
        modifiers: 0,
        isModifierOnly: true,
        label: "Right ⌘"
    )

    static func from(triggerKey: TriggerKey) -> CustomHotkey {
        CustomHotkey(
            keyCode: triggerKey.keyCode,
            modifiers: 0,
            isModifierOnly: true,
            label: triggerKey.shortLabel
        )
    }
}

func agyConfigFilePath() -> String {
    if let env = ProcessInfo.processInfo.environment["AGY_SENSE_CONFIG"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !env.isEmpty {
        return (env as NSString).expandingTildeInPath
    }
    return FileManager.default.homeDirectoryForCurrentUser.path + "/.config/agy-sense/config.json"
}

func loadHotkeyConfig() -> CustomHotkey {
    let path = agyConfigFilePath()
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let hk = root["hotkey"] as? [String: Any],
          let kcNum = hk["key_code"] as? NSNumber else {
        return .defaultRightCommand
    }
    let keyCode = kcNum.int64Value
    let mods = (hk["modifiers"] as? NSNumber)?.uint64Value ?? 0
    let isModOnly = (hk["is_modifier_only"] as? Bool) ?? (modifierFlagMask(for: keyCode) != nil && mods == 0)
    let label = (hk["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let finalLabel = (label?.isEmpty == false) ? label! : "Key \(keyCode)"
    let normMods = isModOnly ? 0 : CGEventFlags(rawValue: mods).intersection(kNormalizedModifierMask).rawValue
    return CustomHotkey(keyCode: keyCode, modifiers: normMods, isModifierOnly: isModOnly, label: finalLabel)
}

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

    var shortLabel: String {
        switch self {
        case .rightOption: return "Right ⌥"
        case .rightCommand: return "Right ⌘"
        case .rightControl: return "Right ⌃"
        case .fn: return "Fn"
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
    case asrDaemon
    case status
    case context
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

enum AudioSource: String {
    case mic = "mic"
    case system = "system"
    case mix = "mix"
}

enum SubmitMode {
    case none
    case enter
    case cmdEnter
}

struct Config {
    var mode: Mode = .ring
    var key: TriggerKey = .rightCommand
    var keyExplicitlySet: Bool = false
    var hotkey: CustomHotkey = .defaultRightCommand
    var baseDir: String = defaultSenseRootDir() + "/audio"
    var outputDir: String = ""
    var ringDir: String = ""
    var systemRingDir: String = ""
    var inboxPath: String = ""
    var transcriptsPath: String = ""
    var noSpawnAsr: Bool = false
    var unmarkedWindowOverride: TimeInterval? = nil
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
    var pathsOnly: Bool = false
    var minDuration: TimeInterval = 0.35
    var ringMinutes: Int = 10
    var tapThreshold: TimeInterval = 0.40
    var preRoll: TimeInterval = 0.55
    var postRoll: TimeInterval = 0.55
    var maxCommitLookback: TimeInterval = 120.0

    // Query / slice / thumbnail options
    var audioSource: AudioSource = .mic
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
        if systemRingDir.isEmpty { systemRingDir = baseDir + "/system-ring" }
        if inboxPath.isEmpty { inboxPath = baseDir + "/inbox.jsonl" }
        if transcriptsPath.isEmpty { transcriptsPath = baseDir + "/transcripts.jsonl" }
    }
}

func activeMarkerPath(sessionId: String) -> String { "/tmp/agy-ptt-active.\(sessionId)" }
func cursorFilePath(sessionId: String) -> String { "/tmp/agy-ptt-cursor.\(sessionId)" }
let kOwnerFilePath = "/tmp/agy-ptt-owner"
let kDaemonPidPath = "/tmp/agy-ptt-daemon.pid"
let kAsrDaemonPidPath = "/tmp/agy-ptt-asr.pid"
func asrSocketPath() -> String { "/tmp/agy-ptt-asr-\(getuid()).sock" }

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

func readAsrDaemonPid() -> Int32? {
    guard let s = try? String(contentsOfFile: kAsrDaemonPidPath, encoding: .utf8),
          let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)),
          isProcessAlive(pid) else {
        return nil
    }
    return pid
}

func writeAsrDaemonPid() {
    try? "\(getpid())\n".write(toFile: kAsrDaemonPidPath, atomically: true, encoding: .utf8)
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
      ./agy-ptt --asr-daemon [options]            Warm resident background ASR daemon (VAD-gated ring transcription)
      ./agy-ptt --status                          Show daemon status, active session owner, warm ASR, and ring buffer stats
      ./agy-ptt --context                         Show live frontmost app, active floating overlays, and matched context_rules
      ./agy-ptt --stop-daemon                     Stop the running --ring / --daemon / --asr-daemon processes
      ./agy-ptt --timeline [--last 60]            Print compact ASCII speech timeline of recent ring buffer (+ [asr])
      ./agy-ptt --thumbnail [--last 180] [--asr auto|sensevoice|paraformer|apple]
                                                  Rough ASR thumbnails of recent ring speech (uses warm ASR if running)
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
      --send-cmd-enter      After pasting in --ring mode, also press Cmd+Return (e.g. web chat apps)
      --ring-minutes <N>    Max rolling ring buffer length in minutes (default: 10 ≈ 19 MB)
      --dir <path>          Clips directory (default: <AGY_SENSE_DIR>/audio/clips)
      --ring-dir <path>     Ring buffer directory (default: <AGY_SENSE_DIR>/audio/ring)
      --inbox <path>        Inbox JSONL path (default: <AGY_SENSE_DIR>/audio/inbox.jsonl)
      --transcripts <path>  Rolling ASR transcript log (default: <AGY_SENSE_DIR>/audio/transcripts.jsonl)
      --unmarked-window <s> Override max silence gap (seconds) for [unmarked-asr] in --wait-next (default: 45)
      --no-spawn-asr        In --ring mode, do not auto-spawn --asr-daemon (e.g. when externally supervised)
                            (AGY_SENSE_DIR defaults to ~/Library/Application Support/AgySense)
      --session <id>        Session/conversation ID for cursor & active marker
      --paths-only          In --wait-next, print only .m4a paths without hot [activity]/[frame]/[asr] context
      --source <src>        Audio source for --timeline/--thumbnail/--slice: mic (default), system, mix
      --system-ring-dir <p> System audio ring directory (default: <AGY_SENSE_DIR>/audio/system-ring)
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
        case "--asr-daemon":
            cfg.mode = .asrDaemon
        case "--no-spawn-asr":
            cfg.noSpawnAsr = true
        case "--status":
            cfg.mode = .status
        case "--context":
            cfg.mode = .context
        case "--unmarked-window":
            i += 1
            guard i < args.count, let s = TimeInterval(args[i]), s >= 0 else {
                fputs("Invalid --unmarked-window\n", stderr); exit(1)
            }
            cfg.unmarkedWindowOverride = s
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
        case "--paths-only":
            cfg.pathsOnly = true
        case "--source":
            i += 1
            guard i < args.count, let src = AudioSource(rawValue: args[i].lowercased()) else {
                fputs("Invalid --source. Choices: mic, system, mix\n", stderr)
                exit(1)
            }
            cfg.audioSource = src
        case "--system-ring-dir":
            i += 1
            guard i < args.count else { fputs("Missing --system-ring-dir\n", stderr); exit(1) }
            cfg.systemRingDir = (args[i] as NSString).expandingTildeInPath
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
            cfg.keyExplicitlySet = true
            cfg.hotkey = CustomHotkey.from(triggerKey: k)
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
        case "--transcripts":
            i += 1
            guard i < args.count else { fputs("Missing --transcripts\n", stderr); exit(1) }
            cfg.transcriptsPath = (args[i] as NSString).expandingTildeInPath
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
    if !cfg.keyExplicitlySet {
        cfg.hotkey = loadHotkeyConfig()
    }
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

func drainNewInboxEntries(inboxPath: String, sessionId: String) -> [InboxEntry] {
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

        var entries: [InboxEntry] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if let lineData = rawLine.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
               let p = obj["path"] as? String {
                let ts = obj["ts"] as? Double ?? 0
                let duration = obj["duration"] as? Double ?? 0
                let startTs = obj["start_ts"] as? Double
                let endTs = obj["end_ts"] as? Double
                let trigger = obj["trigger"] as? String
                entries.append(InboxEntry(ts: ts, startTs: startTs, endTs: endTs, duration: duration, path: p, trigger: trigger))
            }
        }
        writeCursor(sessionId: sessionId, offset: newOffset)
        return entries
    } catch {
        return []
    }
}

// MARK: - Zero-Extra-Turn Hot Context Helpers (--wait-next)

struct HotScreenEvent {
    let ts: Double
    let app: String
    let window: String
    let focusedText: String
    let trigger: String?
    let clickX: Int?
    let clickY: Int?
    let clickTarget: String?
    let selectedText: String?
}

func cleanHotSnippet(_ s: String, limit: Int = 120) -> String {
    let collapsed = s
        .replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
        .replacingOccurrences(of: "\t", with: " ")
        .split(separator: " ", omittingEmptySubsequences: true)
        .joined(separator: " ")
    if collapsed.count <= limit { return collapsed }
    return String(collapsed.prefix(limit)) + "…"
}

func resolveSiblingScreenBinary() -> String? {
    let fm = FileManager.default
    let selfURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let sibling = selfURL.deletingLastPathComponent().appendingPathComponent("agy-screen").path
    if fm.isExecutableFile(atPath: sibling) { return sibling }
    let localBin = fm.homeDirectoryForCurrentUser.path + "/.local/bin/agy-screen"
    if fm.isExecutableFile(atPath: localBin) { return localBin }
    return nil
}

func runProcessWithTimeout(
    executablePath: String,
    arguments: [String],
    environment: [String: String]? = nil,
    timeoutSeconds: Double
) -> (exitCode: Int32, stdout: String)? {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: executablePath)
    proc.arguments = arguments
    if let env = environment { proc.environment = env }
    proc.standardInput = FileHandle.nullDevice

    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    do {
        try proc.run()
    } catch {
        return nil
    }

    var outData = Data()
    let ioGroup = DispatchGroup()
    ioGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        ioGroup.leave()
    }
    ioGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        _ = errPipe.fileHandleForReading.readDataToEndOfFile()
        ioGroup.leave()
    }

    let doneSem = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        proc.waitUntilExit()
        doneSem.signal()
    }

    if doneSem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
        if proc.isRunning { proc.terminate() }
        return nil
    }
    _ = ioGroup.wait(timeout: .now() + 0.3)
    let stdout = String(data: outData, encoding: .utf8) ?? ""
    return (proc.terminationStatus, stdout)
}

func loadHotScreenEvents(fromTs: Double, toTs: Double) -> (lines: [String], preferredFrameTs: Double) {
    let midTs = (fromTs + toTs) / 2.0
    let fm = FileManager.default
    let senseScreen = defaultSenseRootDir() + "/screen"
    let legacyScreen = fm.homeDirectoryForCurrentUser.path + "/Desktop/agy-screen"
    let eventCandidates = [
        senseScreen + "/events.jsonl",
        legacyScreen + "/events.jsonl",
    ]

    var eventsPath: String? = nil
    for p in eventCandidates where fm.fileExists(atPath: p) {
        eventsPath = p
        break
    }

    let winLo = fromTs - 2.0
    let winHi = toTs + 1.0

    if let evPath = eventsPath, let text = try? String(contentsOfFile: evPath, encoding: .utf8) {
        var inWindow: [HotScreenEvent] = []
        var latestAnchor: HotScreenEvent? = nil

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = rawLine.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ts = obj["ts"] as? Double else { continue }
            if ts > winHi { continue }
            if ts < winLo {
                if fromTs - ts <= 300.0 {
                    let ev = HotScreenEvent(
                        ts: ts,
                        app: obj["app"] as? String ?? "",
                        window: obj["window"] as? String ?? "",
                        focusedText: obj["focusedText"] as? String ?? "",
                        trigger: obj["trigger"] as? String,
                        clickX: obj["clickX"] as? Int,
                        clickY: obj["clickY"] as? Int,
                        clickTarget: obj["clickTarget"] as? String,
                        selectedText: obj["selectedText"] as? String
                    )
                    latestAnchor = ev
                }
                continue
            }
            let ev = HotScreenEvent(
                ts: ts,
                app: obj["app"] as? String ?? "",
                window: obj["window"] as? String ?? "",
                focusedText: obj["focusedText"] as? String ?? "",
                trigger: obj["trigger"] as? String,
                clickX: obj["clickX"] as? Int,
                clickY: obj["clickY"] as? Int,
                clickTarget: obj["clickTarget"] as? String,
                selectedText: obj["selectedText"] as? String
            )
            inWindow.append(ev)
        }

        // Prefer last click event inside [fromTs..toTs] for keyframe, else midpoint
        let lastClickInSpan = inWindow.last(where: { $0.trigger == "click" && $0.ts >= fromTs && $0.ts <= toTs })
        let preferredFrameTs = lastClickInSpan?.ts ?? midTs

        let sourceEvents = inWindow.isEmpty ? (latestAnchor.map { [$0] } ?? []) : inWindow
        var deduped: [HotScreenEvent] = []
        var lastSig = ""
        for ev in sourceEvents {
            let sig = "\(ev.app)|\(ev.window)|\(ev.clickTarget ?? "")|\(ev.selectedText ?? "")"
            if sig != lastSig {
                deduped.append(ev)
                lastSig = sig
            }
        }
        let capped = deduped.count > 6 ? Array(deduped.suffix(6)) : deduped

        let lines: [String] = capped.map { ev in
            var parts: [String] = []
            let winPart = ev.window.isEmpty ? "" : " \(cleanHotSnippet(ev.window, limit: 80))"
            parts.append("\(formatLocalTime(ev.ts)) [\(ev.app)]\(winPart)")
            if let ct = ev.clickTarget, !ct.isEmpty {
                if let cx = ev.clickX, let cy = ev.clickY {
                    parts.append("click=(\(cx),\(cy)) \(cleanHotSnippet(ct, limit: 80))")
                } else {
                    parts.append("click=\(cleanHotSnippet(ct, limit: 80))")
                }
            }
            if let sel = ev.selectedText, !sel.isEmpty {
                parts.append("sel=\"\(cleanHotSnippet(sel, limit: 100))\"")
            } else if ev.clickTarget == nil && !ev.focusedText.isEmpty {
                parts.append("focus=\(cleanHotSnippet(ev.focusedText, limit: 80))")
            }
            return "[activity] " + parts.joined(separator: " | ")
        }
        return (lines, preferredFrameTs)
    }

    // Fallback: parse activity.log directly if events.jsonl is absent
    let logCandidates = [
        senseScreen + "/activity.log",
        legacyScreen + "/activity.log",
    ]
    for lp in logCandidates where fm.fileExists(atPath: lp) {
        guard let text = try? String(contentsOfFile: lp, encoding: .utf8) else { continue }
        var matched: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let cols = rawLine.split(separator: "\t", omittingEmptySubsequences: false)
            guard cols.count >= 4, let ts = Double(cols[1]), ts >= winLo && ts <= winHi else { continue }
            let hms = String(cols[0])
            let app = String(cols[2])
            let win = cleanHotSnippet(String(cols[3]), limit: 80)
            let extras = cols.dropFirst(4).filter { !$0.hasPrefix("chunk=") }.map { String($0) }
            let tail = extras.isEmpty ? "" : " | " + extras.joined(separator: " | ")
            let line = "[activity] \(hms) \(app) \(win)\(tail)"
            if matched.last != line { matched.append(line) }
        }
        let capped = matched.count > 6 ? Array(matched.suffix(6)) : matched
        return (capped, midTs)
    }

    return ([], midTs)
}

func extractHotFrame(at ts: Double) -> String? {
    guard let screenBin = resolveSiblingScreenBinary() else { return nil }
    guard let res = runProcessWithTimeout(
        executablePath: screenBin,
        arguments: ["--frame", "--at", String(format: "%.3f", ts)],
        timeoutSeconds: 1.5
    ), res.exitCode == 0 else {
        return nil
    }
    let path = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        .split(separator: "\n")
        .last
        .map(String.init) ?? ""
    guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return nil }
    return path
}

// MARK: - Window/Overlay Context Capture & Declarative Context Rules

struct OverlayAppInfo: Equatable {
    let app: String
    let bundleId: String
    let window: String
}

struct WindowContextSnapshot: Equatable {
    var app: String
    var bundleId: String
    var window: String
    var overlays: [OverlayAppInfo]

    static let empty = WindowContextSnapshot(app: "", bundleId: "", window: "", overlays: [])

    mutating func merge(from other: WindowContextSnapshot) {
        if !other.app.isEmpty {
            self.app = other.app
            self.bundleId = other.bundleId
            if !other.window.isEmpty {
                self.window = other.window
            }
        }
        for ov in other.overlays {
            let exists = self.overlays.contains {
                $0.app.caseInsensitiveCompare(ov.app) == .orderedSame &&
                $0.bundleId.caseInsensitiveCompare(ov.bundleId) == .orderedSame &&
                $0.window == ov.window
            }
            if !exists {
                self.overlays.append(ov)
            }
        }
    }
}

enum ContextScope: String {
    case any = "any"
    case frontmost = "frontmost"
    case overlay = "overlay"
}

enum UnmarkedPolicy: String {
    case tag = "tag"
    case fold = "fold"
    case suppress = "suppress"
    case drop = "drop"
}

struct ContextRule {
    let tag: String
    let scope: ContextScope
    let apps: [String]
    let bundleIds: [String]
    let windows: [String]
    let unmarked: UnmarkedPolicy
    let isDefault: Bool
}

struct AudioContextConfig {
    let rules: [ContextRule]
    let customRuleCount: Int
    let includeDefaults: Bool
    let unmarkedMaxGapSeconds: Double
    let unmarkedLookbackSeconds: Double
}

struct ContextEvaluation {
    let badges: [String]       // e.g. ["dictation:Spokenly"] or ["meeting"]
    let tags: [String]         // e.g. ["dictation"]
    let policy: UnmarkedPolicy
    let matchedRuleTag: String?
}

func globMatch(pattern rawPattern: String, text rawText: String) -> Bool {
    let p = Array(rawPattern.lowercased())
    let s = Array(rawText.lowercased())
    var pi = 0
    var si = 0
    var starIdx = -1
    var matchIdx = 0
    while si < s.count {
        if pi < p.count && (p[pi] == "?" || p[pi] == s[si]) {
            pi += 1
            si += 1
        } else if pi < p.count && p[pi] == "*" {
            starIdx = pi
            matchIdx = si
            pi += 1
        } else if starIdx != -1 {
            pi = starIdx + 1
            matchIdx += 1
            si = matchIdx
        } else {
            return false
        }
    }
    while pi < p.count && p[pi] == "*" {
        pi += 1
    }
    return pi == p.count
}

func matchAppOrBundlePattern(_ pattern: String, against value: String) -> Bool {
    guard !pattern.isEmpty, !value.isEmpty else { return false }
    if pattern.contains("*") || pattern.contains("?") {
        return globMatch(pattern: pattern, text: value)
    }
    return value.caseInsensitiveCompare(pattern) == .orderedSame
}

func matchWindowPattern(_ pattern: String, against value: String) -> Bool {
    guard !pattern.isEmpty, !value.isEmpty else { return false }
    if pattern.contains("*") || pattern.contains("?") {
        return globMatch(pattern: pattern, text: value)
    }
    return value.lowercased().contains(pattern.lowercased())
}

func builtInContextRules() -> [ContextRule] {
    [
        ContextRule(
            tag: "dictation",
            scope: .overlay,
            apps: [
                "Spokenly",
                "Superwhisper",
                "Wispr Flow",
                "MacWhisper",
                "VoiceInk",
                "Aqua Voice",
                "Dictation",
            ],
            bundleIds: [
                "app.spokenly*",
                "com.superwhisper*",
                "*wispr*",
                "com.goodsnooze.MacWhisper*",
                "*voiceink*",
                "*aquavoice*",
                "com.apple.SpeechRecognitionCore*",
            ],
            windows: [],
            unmarked: .suppress,
            isDefault: true
        ),
        ContextRule(
            tag: "meeting",
            scope: .any,
            apps: [
                "zoom.us",
                "FaceTime",
                "Microsoft Teams",
                "Webex",
                "Around",
            ],
            bundleIds: [
                "us.zoom.xos*",
                "com.apple.FaceTime",
                "com.microsoft.teams*",
                "com.cisco.webex*",
            ],
            windows: [],
            unmarked: .tag,
            isDefault: true
        ),
        ContextRule(
            tag: "meeting",
            scope: .any,
            apps: [],
            bundleIds: [],
            windows: [
                "Google Meet",
                "Meet - ",
                "Zoom Meeting",
                "Slack | Huddle",
                "Huddle —",
            ],
            unmarked: .tag,
            isDefault: true
        ),
    ]
}

func parseStringList(_ raw: Any?) -> [String] {
    if let s = raw as? String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? [] : [trimmed]
    }
    if let arr = raw as? [Any] {
        return arr.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
    return []
}

private let contextConfigLock = NSLock()
private var cachedContextConfigPath: String = ""
private var cachedContextConfigMtime: Double = -1
private var cachedContextConfigValue: AudioContextConfig? = nil

func loadAudioContextConfig() -> AudioContextConfig {
    let path = agyConfigFilePath()
    var st = stat()
    let mtime: Double
    if stat(path, &st) == 0 {
        mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
    } else {
        mtime = -2
    }

    contextConfigLock.lock()
    if let cached = cachedContextConfigValue,
       cachedContextConfigPath == path,
       cachedContextConfigMtime == mtime {
        contextConfigLock.unlock()
        return cached
    }
    contextConfigLock.unlock()

    var includeDefaults = true
    var unmarkedMaxGap: Double = 45.0
    var unmarkedLookback: Double = 90.0
    var customRules: [ContextRule] = []

    if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
       let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        if let inc = root["default_context_rules"] as? Bool {
            includeDefaults = inc
        }
        if let g = (root["unmarked_max_gap_seconds"] as? NSNumber)?.doubleValue, g >= 0 {
            unmarkedMaxGap = g
        }
        if let lb = (root["unmarked_lookback_seconds"] as? NSNumber)?.doubleValue, lb >= 0 {
            unmarkedLookback = lb
        }
        if let rawRules = root["context_rules"] as? [[String: Any]] {
            for r in rawRules {
                let tag = (r["tag"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !tag.isEmpty else { continue }
                let matchObj = (r["match"] as? [String: Any]) ?? r
                let scopeRaw = (matchObj["scope"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "any"
                let scope = ContextScope(rawValue: scopeRaw) ?? .any
                let apps = parseStringList(matchObj["app"])
                let bundleIds = parseStringList(matchObj["bundle_id"])
                let windows = parseStringList(matchObj["window"])
                guard !apps.isEmpty || !bundleIds.isEmpty || !windows.isEmpty else { continue }
                let policyRaw = (r["unmarked"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "tag"
                let policy = UnmarkedPolicy(rawValue: policyRaw) ?? .tag
                customRules.append(ContextRule(
                    tag: tag,
                    scope: scope,
                    apps: apps,
                    bundleIds: bundleIds,
                    windows: windows,
                    unmarked: policy,
                    isDefault: false
                ))
            }
        }
    }

    if unmarkedLookback < unmarkedMaxGap {
        unmarkedLookback = unmarkedMaxGap
    }

    let allRules = includeDefaults ? (customRules + builtInContextRules()) : customRules
    let cfg = AudioContextConfig(
        rules: allRules,
        customRuleCount: customRules.count,
        includeDefaults: includeDefaults,
        unmarkedMaxGapSeconds: unmarkedMaxGap,
        unmarkedLookbackSeconds: unmarkedLookback
    )

    contextConfigLock.lock()
    cachedContextConfigPath = path
    cachedContextConfigMtime = mtime
    cachedContextConfigValue = cfg
    contextConfigLock.unlock()
    return cfg
}

func matchRule(_ rule: ContextRule, candidate: (app: String, bundleId: String, window: String)) -> Bool {
    let hasAppFilter = !rule.apps.isEmpty || !rule.bundleIds.isEmpty
    if hasAppFilter {
        let appHit = rule.apps.contains { matchAppOrBundlePattern($0, against: candidate.app) }
        let bidHit = rule.bundleIds.contains { matchAppOrBundlePattern($0, against: candidate.bundleId) }
        if !appHit && !bidHit { return false }
    }
    if !rule.windows.isEmpty {
        let winHit = rule.windows.contains { matchWindowPattern($0, against: candidate.window) }
        if !winHit { return false }
    }
    return true
}

func evaluateContextRules(snapshot: WindowContextSnapshot, config: AudioContextConfig) -> ContextEvaluation {
    var badges: [String] = []
    var tags: [String] = []
    var effectivePolicy: UnmarkedPolicy = .tag
    var matchedRuleTag: String? = nil

    for rule in config.rules {
        var matchedOverlayApp: String? = nil
        var didMatch = false

        if rule.scope == .any || rule.scope == .frontmost {
            if !snapshot.app.isEmpty || !snapshot.bundleId.isEmpty || !snapshot.window.isEmpty {
                if matchRule(rule, candidate: (snapshot.app, snapshot.bundleId, snapshot.window)) {
                    didMatch = true
                }
            }
        }
        if !didMatch && (rule.scope == .any || rule.scope == .overlay) {
            for ov in snapshot.overlays {
                if matchRule(rule, candidate: (ov.app, ov.bundleId, ov.window)) {
                    didMatch = true
                    matchedOverlayApp = ov.app
                    break
                }
            }
        }

        if didMatch {
            if matchedRuleTag == nil {
                matchedRuleTag = rule.tag
                effectivePolicy = rule.unmarked
            }
            if !tags.contains(rule.tag) {
                tags.append(rule.tag)
            }
            let badge: String
            if let ovApp = matchedOverlayApp, !ovApp.isEmpty,
               ovApp.caseInsensitiveCompare(snapshot.app) != .orderedSame {
                badge = "\(rule.tag):\(ovApp)"
            } else {
                badge = rule.tag
            }
            if !badges.contains(badge) {
                badges.append(badge)
            }
        }
    }

    return ContextEvaluation(badges: badges, tags: tags, policy: effectivePolicy, matchedRuleTag: matchedRuleTag)
}

func formatContextBadges(app: String, badges: [String]) -> String {
    var parts: [String] = []
    if !app.isEmpty {
        parts.append("[app:\(app)]")
    }
    for b in badges {
        parts.append("[context:\(b)]")
    }
    return parts.joined(separator: " ")
}

func isTrivialFillerSpeech(_ raw: String) -> Bool {
    let fillerWords: Set<String> = [
        "嗯", "啊", "呃", "哦", "唔", "唉", "噢", "哈", "诶", "欸", "呵", "哼", "嘿", "呀", "哎",
        "um", "uh", "hmm", "hm", "ah", "oh", "er", "erm", "mhm",
    ]
    let punctSet = CharacterSet.whitespacesAndNewlines
        .union(.punctuationCharacters)
        .union(.symbols)
    let stripped = raw.unicodeScalars.filter { !punctSet.contains($0) }
    let cleaned = String(String.UnicodeScalarView(stripped))
    if cleaned.isEmpty { return true }

    let tokens = raw
        .components(separatedBy: punctSet)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        .filter { !$0.isEmpty }
    if tokens.isEmpty { return true }

    // Check if every token (or every CJK char inside it) is purely filler
    var nonFillerChars = 0
    for tok in tokens {
        if fillerWords.contains(tok) { continue }
        for ch in tok {
            if !fillerWords.contains(String(ch)) {
                nonFillerChars += 1
            }
        }
    }
    return nonFillerChars < 2
}

final class WindowContextCollector {
    private let lock = NSLock()
    private var pidBundleCache: [Int32: String] = [:]
    private var frontPid: Int32 = 0
    private var frontApp: String = ""
    private var frontBundleId: String = ""

    private let ignoredOwners: Set<String> = [
        "Window Server",
        "Dock",
        "Control Center",
        "Notification Center",
        "SystemUIServer",
        "TextInputMenuAgent",
        "Spotlight",
    ]
    private let ignoredBundleIds: Set<String> = [
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver",
        "com.apple.TextInputMenuAgent",
        "com.apple.Spotlight",
        "com.apple.dock",
    ]

    func updateFrontmost(app: NSRunningApplication?) {
        guard let app else { return }
        let pid = app.processIdentifier
        let name = app.localizedName ?? ""
        let bid = app.bundleIdentifier ?? ""
        lock.lock()
        frontPid = pid
        frontApp = name
        frontBundleId = bid
        if !bid.isEmpty { pidBundleCache[pid] = bid }
        lock.unlock()
    }

    func refreshFrontmostSyncOnMain() {
        if Thread.isMainThread {
            updateFrontmost(app: NSWorkspace.shared.frontmostApplication)
        } else {
            DispatchQueue.main.sync {
                self.updateFrontmost(app: NSWorkspace.shared.frontmostApplication)
            }
        }
    }

    private func bundleId(for pid: Int32) -> String {
        lock.lock()
        if let cached = pidBundleCache[pid] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let bid = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        lock.lock()
        if pidBundleCache.count > 256 {
            pidBundleCache.removeAll(keepingCapacity: true)
        }
        pidBundleCache[pid] = bid
        lock.unlock()
        return bid
    }

    func captureSnapshot() -> WindowContextSnapshot {
        lock.lock()
        let curFrontPid = frontPid
        let curFrontApp = frontApp
        let curFrontBid = frontBundleId
        lock.unlock()

        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let rawList = (CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]]) ?? []
        let selfPid = getpid()

        var frontWindowTitle = ""
        var resolvedFrontPid = curFrontPid
        var resolvedFrontApp = curFrontApp
        var resolvedFrontBid = curFrontBid
        var sawFrontLayer0 = false
        var overlays: [OverlayAppInfo] = []
        var seenOverlayKeys = Set<String>()

        // First pass: locate frontmost normal window if frontPid is known
        for w in rawList {
            let pid = (w[kCGWindowOwnerPID as String] as? Int32) ?? 0
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            let bounds = (w[kCGWindowBounds as String] as? [String: Any]) ?? [:]
            let width = (bounds["Width"] as? Double) ?? 0
            let height = (bounds["Height"] as? Double) ?? 0
            let owner = (w[kCGWindowOwnerName as String] as? String) ?? ""
            let name = (w[kCGWindowName as String] as? String) ?? ""

            guard alpha > 0.01, layer == 0, width >= 60, height >= 40 else { continue }
            if resolvedFrontPid > 0 {
                if pid == resolvedFrontPid && frontWindowTitle.isEmpty {
                    frontWindowTitle = cleanHotSnippet(name, limit: 160)
                    break
                }
            } else if !ignoredOwners.contains(owner) && pid != selfPid {
                resolvedFrontPid = pid
                resolvedFrontApp = owner
                resolvedFrontBid = bundleId(for: pid)
                frontWindowTitle = cleanHotSnippet(name, limit: 160)
                break
            }
        }

        // Second pass: collect active visible floating / above-frontmost overlays
        for w in rawList {
            let pid = (w[kCGWindowOwnerPID as String] as? Int32) ?? 0
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            let bounds = (w[kCGWindowBounds as String] as? [String: Any]) ?? [:]
            let width = (bounds["Width"] as? Double) ?? 0
            let height = (bounds["Height"] as? Double) ?? 0
            let y = (bounds["Y"] as? Double) ?? 0
            let owner = (w[kCGWindowOwnerName as String] as? String) ?? ""
            let name = (w[kCGWindowName as String] as? String) ?? ""

            if layer == 0 && pid == resolvedFrontPid && width >= 60 && height >= 40 && alpha > 0.01 {
                sawFrontLayer0 = true
                continue
            }

            guard alpha > 0.01, layer >= 0, layer < 2000, width >= 24, height >= 12 else { continue }
            guard pid != selfPid, pid != resolvedFrontPid else { continue }
            guard !owner.isEmpty, !ignoredOwners.contains(owner) else { continue }

            // Exclude macOS menu-bar NSStatusItem icons (layer 25, top strip, narrow or named Item-0)
            let isMenuBarStatusIcon = (layer == 25 && y <= 12 && height <= 38 && (name == "Item-0" || width <= 130))
            if isMenuBarStatusIcon { continue }

            // Only windows floating above normal layer OR normal-layer HUDs stacked IN FRONT OF frontmost window
            let isFloatingOrAboveFront = (layer > 0) || (layer == 0 && !sawFrontLayer0)
            guard isFloatingOrAboveFront else { continue }

            let bid = bundleId(for: pid)
            if ignoredBundleIds.contains(bid) { continue }
            // Skip macOS passive full-screen Screenshot backdrop and own untitled edge-glow overlay
            if bid == "com.apple.screencaptureui" && name.isEmpty { continue }
            if (owner == "AgySense" || owner == "agy-screen") && name.isEmpty { continue }
            // Skip tiny macOS Caps-Lock / input-source cursor badge
            if bid == "com.apple.TextInputUI.xpc.CursorUIViewService" && width < 60 && height < 32 { continue }

            let cleanName = cleanHotSnippet(name, limit: 120)
            let key = "\(owner.lowercased())|\(bid.lowercased())|\(cleanName)"
            if seenOverlayKeys.insert(key).inserted {
                overlays.append(OverlayAppInfo(app: owner, bundleId: bid, window: cleanName))
            }
        }

        return WindowContextSnapshot(
            app: resolvedFrontApp,
            bundleId: resolvedFrontBid,
            window: frontWindowTitle,
            overlays: overlays
        )
    }
}

func lookupHistoricalFrontmostContext(fromTs: Double, toTs: Double) -> WindowContextSnapshot {
    let senseScreen = defaultSenseRootDir() + "/screen/events.jsonl"
    guard let text = try? String(contentsOfFile: senseScreen, encoding: .utf8) else { return .empty }
    var bestApp = ""
    var bestBid = ""
    var bestWin = ""
    let midTs = (fromTs + toTs) / 2.0
    var bestDist = Double.greatestFiniteMagnitude
    for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
        guard let data = rawLine.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ts = obj["ts"] as? Double else { continue }
        if ts < fromTs - 60.0 || ts > toTs + 5.0 { continue }
        let dist = abs(ts - midTs)
        if dist < bestDist {
            bestDist = dist
            bestApp = obj["app"] as? String ?? ""
            bestBid = obj["bundleId"] as? String ?? ""
            bestWin = obj["window"] as? String ?? ""
        }
    }
    return WindowContextSnapshot(app: bestApp, bundleId: bestBid, window: bestWin, overlays: [])
}

// MARK: - Warm Resident ASR Runtime, Socket RPC & Rolling Transcripts

struct LocalSherpaRuntime {
    let backend: AsrBackend
    let libDir: String
    let modelPath: String
    let tokensPath: String
}

struct TranscriptEntry {
    let ts: Double
    let startTs: Double
    let endTs: Double
    let duration: Double
    let source: String
    let backend: String
    let lang: String
    let event: String
    let text: String
    let app: String
    let bundleId: String
    let window: String
    let overlays: [OverlayAppInfo]
    let tags: [String]

    var contextSnapshot: WindowContextSnapshot {
        WindowContextSnapshot(app: app, bundleId: bundleId, window: window, overlays: overlays)
    }
}

func cleanSherpaTag(_ raw: String) -> String {
    raw.replacingOccurrences(of: "<|", with: "")
        .replacingOccurrences(of: "|>", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

func isWarmAsrEnabledInConfig() -> Bool {
    if let env = ProcessInfo.processInfo.environment["AGY_ASR_RESIDENT"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
       !env.isEmpty {
        return !(env == "0" || env == "false" || env == "off" || env == "no")
    }
    let path = agyConfigFilePath()
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return true
    }
    if let b = obj["asr_resident"] as? Bool { return b }
    if let s = obj["asr_resident"] as? String {
        let lower = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !(lower == "0" || lower == "false" || lower == "off" || lower == "no")
    }
    return true
}

func resolveSherpaLibDir() -> String? {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path
    let candidates = [
        home + "/.local/share/agy-sense/sherpa-onnx/lib",
        "/opt/homebrew/lib",
        "/usr/local/lib",
    ]
    for dir in candidates {
        if fm.fileExists(atPath: dir + "/libsherpa-onnx-c-api.dylib") &&
            fm.fileExists(atPath: dir + "/libonnxruntime.dylib") {
            return dir
        }
    }
    return nil
}

func resolveLocalSherpaRuntime(preferred: AsrBackend = .auto, customModelDir: String = "") -> LocalSherpaRuntime? {
    guard let libDir = resolveSherpaLibDir() else { return nil }
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path
    let senseDir = home + "/.local/share/agy-sense/models/sense-voice-int8"
    let paraDir = home + "/.local/share/agy-sense/models/paraformer-zh-small"

    var requested = preferred
    if requested == .auto {
        let requestedRaw = ProcessInfo.processInfo.environment["AGY_ASR_BACKEND"]
            ?? loadAsrUserConfig()["asr_backend"]
            ?? "auto"
        requested = AsrBackend(rawValue: requestedRaw.lowercased()) ?? .auto
    }

    func makeRuntime(_ backend: AsrBackend, _ dir: String) -> LocalSherpaRuntime? {
        let modelPath = dir + "/model.int8.onnx"
        let tokensPath = dir + "/tokens.txt"
        guard fm.fileExists(atPath: modelPath), fm.fileExists(atPath: tokensPath) else { return nil }
        return LocalSherpaRuntime(backend: backend, libDir: libDir, modelPath: modelPath, tokensPath: tokensPath)
    }

    switch requested {
    case .apple:
        return nil
    case .sensevoice:
        return makeRuntime(.sensevoice, customModelDir.isEmpty ? senseDir : customModelDir)
    case .paraformer:
        return makeRuntime(.paraformer, customModelDir.isEmpty ? paraDir : customModelDir)
    case .auto:
        if let rt = makeRuntime(.sensevoice, senseDir) { return rt }
        if let rt = makeRuntime(.paraformer, paraDir) { return rt }
        return nil
    }
}

func loadTranscriptEntries(path: String, source: String? = nil, minEndTs: Double? = nil) -> [TranscriptEntry] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
    var entries: [TranscriptEntry] = []
    for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
        guard let data = rawLine.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let startTs = obj["start_ts"] as? Double,
              let endTs = obj["end_ts"] as? Double,
              let txt = obj["text"] as? String else { continue }
        let src = obj["source"] as? String ?? "mic"
        if let filterSrc = source, src != filterSrc { continue }
        if let minE = minEndTs, endTs < minE { continue }
        let cleaned = txt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { continue }

        var overlays: [OverlayAppInfo] = []
        if let rawOverlays = obj["overlays"] as? [[String: Any]] {
            for ov in rawOverlays {
                let oa = ov["app"] as? String ?? ""
                let ob = ov["bundle_id"] as? String ?? ""
                let ow = ov["window"] as? String ?? ""
                if !oa.isEmpty || !ob.isEmpty {
                    overlays.append(OverlayAppInfo(app: oa, bundleId: ob, window: ow))
                }
            }
        }
        let tags = (obj["tags"] as? [String]) ?? []

        entries.append(TranscriptEntry(
            ts: obj["ts"] as? Double ?? endTs,
            startTs: startTs,
            endTs: endTs,
            duration: obj["duration"] as? Double ?? max(0.0, endTs - startTs),
            source: src,
            backend: obj["backend"] as? String ?? "",
            lang: obj["lang"] as? String ?? "",
            event: obj["event"] as? String ?? "",
            text: cleaned,
            app: obj["app"] as? String ?? "",
            bundleId: obj["bundle_id"] as? String ?? "",
            window: obj["window"] as? String ?? "",
            overlays: overlays,
            tags: tags
        ))
    }
    return entries.sorted { $0.startTs < $1.startTs }
}

func serializeTranscriptEntry(_ entry: TranscriptEntry) -> String? {
    var obj: [String: Any] = [
        "ts": (entry.ts * 1000).rounded() / 1000,
        "start_ts": (entry.startTs * 1000).rounded() / 1000,
        "end_ts": (entry.endTs * 1000).rounded() / 1000,
        "duration": (entry.duration * 100).rounded() / 100,
        "source": entry.source,
        "backend": entry.backend,
        "lang": entry.lang,
        "event": entry.event,
        "text": entry.text,
    ]
    if !entry.app.isEmpty { obj["app"] = entry.app }
    if !entry.bundleId.isEmpty { obj["bundle_id"] = entry.bundleId }
    if !entry.window.isEmpty { obj["window"] = entry.window }
    if !entry.overlays.isEmpty {
        obj["overlays"] = entry.overlays.map { ov -> [String: String] in
            var d: [String: String] = ["app": ov.app]
            if !ov.bundleId.isEmpty { d["bundle_id"] = ov.bundleId }
            if !ov.window.isEmpty { d["window"] = ov.window }
            return d
        }
    }
    if !entry.tags.isEmpty { obj["tags"] = entry.tags }

    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
          let line = String(data: data, encoding: .utf8) else {
        return nil
    }
    return line
}

func makeUnixSockAddr(path: String) -> sockaddr_un? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let utf8 = Array(path.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    guard utf8.count < maxLen else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
        rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
        for (i, b) in utf8.enumerated() {
            rawBuf[i] = b
        }
    }
    return addr
}

func setSocketTimeouts(fd: Int32, seconds: Double) {
    let clamped = max(0.1, seconds)
    let sec = Int(clamped)
    let usec = Int32((clamped - Double(sec)) * 1_000_000.0)
    var tv = timeval(tv_sec: sec, tv_usec: usec)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
}

func queryWarmAsrSocket(payload: [String: Any], timeoutSeconds: Double = 2.0) -> [String: Any]? {
    let sockPath = asrSocketPath()
    guard FileManager.default.fileExists(atPath: sockPath) else { return nil }
    guard var addr = makeUnixSockAddr(path: sockPath) else { return nil }
    guard var reqData = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return nil }
    reqData.append(UInt8(ascii: "\n"))

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    setSocketTimeouts(fd: fd, seconds: timeoutSeconds)

    let connectRes = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
            connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connectRes == 0 else { return nil }

    var sent = 0
    let writeOK = reqData.withUnsafeBytes { rawBuf -> Bool in
        guard let base = rawBuf.baseAddress else { return false }
        while sent < reqData.count {
            let n = write(fd, base.advanced(by: sent), reqData.count - sent)
            if n <= 0 { return false }
            sent += n
        }
        return true
    }
    guard writeOK else { return nil }

    var respData = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while respData.count < 262_144 {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { break }
        respData.append(buf, count: n)
        if buf[0..<n].contains(UInt8(ascii: "\n")) { break }
    }
    guard !respData.isEmpty else { return nil }
    if let nl = respData.firstIndex(of: UInt8(ascii: "\n")) {
        respData = respData.prefix(nl)
    }
    return (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any]
}

func readSamplesFromAudioFile(path: String) -> [Int16] {
    guard FileManager.default.fileExists(atPath: path),
          let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else {
        return []
    }
    let srcFormat = file.processingFormat
    guard srcFormat.sampleRate > 0 else { return [] }
    guard let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: kSampleRate,
        channels: 1,
        interleaved: true
    ) else {
        return []
    }

    let totalFrames = AVAudioFrameCount(max(0, file.length))
    guard totalFrames > 0 else { return [] }
    let chunkFrames: AVAudioFrameCount = 32_768
    var output: [Int16] = []
    output.reserveCapacity(Int(Double(totalFrames) * (kSampleRate / srcFormat.sampleRate)) + 1024)

    if abs(srcFormat.sampleRate - kSampleRate) < 1.0 && srcFormat.channelCount == 1 {
        guard let buf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: chunkFrames) else { return [] }
        while file.framePosition < file.length {
            buf.frameLength = 0
            do {
                try file.read(into: buf, frameCount: chunkFrames)
            } catch {
                break
            }
            let n = Int(buf.frameLength)
            if n == 0 { break }
            if let ch = buf.floatChannelData?[0] {
                for i in 0..<n {
                    let clamped = max(-1.0, min(1.0, ch[i]))
                    output.append(Int16(clamping: Int32((clamped * 32767.0).rounded())))
                }
            }
        }
        return output
    }

    guard let converter = AVAudioConverter(from: srcFormat, to: targetFormat) else { return [] }
    guard let inBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: chunkFrames) else { return [] }
    let ratio = kSampleRate / srcFormat.sampleRate
    let outCap = AVAudioFrameCount(ceil(Double(chunkFrames) * ratio)) + 64
    guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return [] }

    var reachedEOF = false
    while !reachedEOF {
        outBuf.frameLength = 0
        var convErr: NSError?
        let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
            if file.framePosition >= file.length {
                reachedEOF = true
                outStatus.pointee = .endOfStream
                return nil
            }
            inBuf.frameLength = 0
            do {
                try file.read(into: inBuf, frameCount: chunkFrames)
                if inBuf.frameLength == 0 {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return inBuf
            } catch {
                reachedEOF = true
                outStatus.pointee = .endOfStream
                return nil
            }
        }
        if status == .error { break }
        let n = Int(outBuf.frameLength)
        if n > 0, let ptr = outBuf.int16ChannelData?[0] {
            output.append(contentsOf: UnsafeBufferPointer(start: ptr, count: n))
        }
        if status == .endOfStream { break }
    }
    return output
}

func resolveLocalSherpaModelForHotAsr() -> (AsrBackend, String)? {
    guard resolveSherpaBinary() != nil else { return nil }
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path
    let senseDir = home + "/.local/share/agy-sense/models/sense-voice-int8"
    let paraDir = home + "/.local/share/agy-sense/models/paraformer-zh-small"

    let requestedRaw = ProcessInfo.processInfo.environment["AGY_ASR_BACKEND"]
        ?? loadAsrUserConfig()["asr_backend"]
        ?? "auto"
    let requested = AsrBackend(rawValue: requestedRaw.lowercased()) ?? .auto

    switch requested {
    case .apple:
        return nil
    case .sensevoice:
        return fm.fileExists(atPath: senseDir + "/model.int8.onnx") ? (.sensevoice, senseDir) : nil
    case .paraformer:
        return fm.fileExists(atPath: paraDir + "/model.int8.onnx") ? (.paraformer, paraDir) : nil
    case .auto:
        if fm.fileExists(atPath: senseDir + "/model.int8.onnx") { return (.sensevoice, senseDir) }
        if fm.fileExists(atPath: paraDir + "/model.int8.onnx") { return (.paraformer, paraDir) }
        return nil
    }
}

func runHotAsrPreview(entry: InboxEntry, startTs: Double, endTs: Double, config: Config) -> String? {
    let dur = max(entry.duration, endTs - startTs)
    guard dur >= 0.25 else { return nil }

    // 1. Fast path: query warm resident ASR daemon (works for any duration, ~0-250ms)
    if let resp = queryWarmAsrSocket(
        payload: [
            "op": "flush_range",
            "start_ts": startTs,
            "end_ts": endTs,
            "source": "mic",
            "audio_path": entry.path,
        ],
        timeoutSeconds: 3.2
    ), (resp["ok"] as? Bool) == true {
        if let rawText = resp["text"] as? String {
            let cleaned = cleanHotSnippet(rawText, limit: 800)
            if !cleaned.isEmpty { return cleaned }
        }
        return nil
    }

    // 2. Fallback: read pre-computed rolling transcripts.jsonl if present
    let cached = loadTranscriptEntries(path: config.transcriptsPath, source: "mic", minEndTs: startTs - 0.5)
    let matched = cached.filter { seg in
        let overlap = min(seg.endTs, endTs) - max(seg.startTs, startTs)
        let minNeed = min(0.25, max(0.10, (seg.endTs - seg.startTs) * 0.35))
        return overlap >= minNeed
    }
    if !matched.isEmpty {
        let joined = cleanHotSnippet(matched.map { $0.text }.joined(separator: " "), limit: 800)
        if !joined.isEmpty { return joined }
    }

    // 3. Cold-start CLI fallback only when daemon is not running (capped at 45s)
    guard dur <= 45.0 else { return nil }
    guard let bin = resolveSherpaBinary(),
          let (backend, modelDir) = resolveLocalSherpaModelForHotAsr() else {
        return nil
    }
    let modelPath = modelDir + "/model.int8.onnx"
    let tokensPath = modelDir + "/tokens.txt"
    guard FileManager.default.fileExists(atPath: modelPath),
          FileManager.default.fileExists(atPath: tokensPath) else { return nil }

    let samples = readRingSamples(ringDir: config.ringDir, fromTs: startTs, toTs: endTs)
    guard !samples.isEmpty else { return nil }

    // Split into <= 25s temp WAV chunks
    let pid = getpid()
    let maxChunkSamples = Int(25.0 * kSampleRate)
    var wavPaths: [String] = []
    var offset = 0
    var part = 0
    while offset < samples.count {
        let hi = min(samples.count, offset + maxChunkSamples)
        if hi - offset < Int(0.25 * kSampleRate) && !wavPaths.isEmpty { break }
        let wavPath = "/tmp/agy-hot-asr-\(pid)-\(part).wav"
        if (try? writeRIFFWav16kMono(samples: Array(samples[offset..<hi]), path: wavPath)) != nil {
            wavPaths.append(wavPath)
        }
        offset = hi
        part += 1
    }
    defer {
        for p in wavPaths { try? FileManager.default.removeItem(atPath: p) }
    }
    guard !wavPaths.isEmpty else { return nil }

    var args: [String] = [
        "--tokens=\(tokensPath)",
        "--num-threads=4",
    ]
    if backend == .sensevoice {
        args.append("--sense-voice-model=\(modelPath)")
        args.append("--sense-voice-use-itn=1")
    } else {
        args.append("--paraformer=\(modelPath)")
    }
    args.append(contentsOf: wavPaths)

    var env = ProcessInfo.processInfo.environment
    let libDir = ((bin as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent + "/lib"
    env["DYLD_LIBRARY_PATH"] = libDir + (env["DYLD_LIBRARY_PATH"].map { ":\($0)" } ?? "")

    guard let res = runProcessWithTimeout(
        executablePath: bin,
        arguments: args,
        environment: env,
        timeoutSeconds: 2.5
    ), res.exitCode == 0 else {
        return nil
    }

    var texts: [String] = []
    for rawLine in res.stdout.split(separator: "\n", omittingEmptySubsequences: true) {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("{"), line.hasSuffix("}"),
              let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let t = obj["text"] as? String else { continue }
        let cleaned = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty { texts.append(cleaned) }
    }
    let joined = cleanHotSnippet(texts.joined(separator: " "), limit: 800)
    return joined.isEmpty ? nil : joined
}

func findUnmarkedPriorSpeechLines(
    entryStartTs: Double,
    config: Config,
    inboxEntries: [InboxEntry],
    metaEntries: [InboxEntry]
) -> [String] {
    let ctxCfg = loadAudioContextConfig()
    let maxGap = config.unmarkedWindowOverride ?? ctxCfg.unmarkedMaxGapSeconds
    let maxLookback = max(maxGap, config.unmarkedWindowOverride ?? ctxCfg.unmarkedLookbackSeconds)
    guard maxGap > 0 else { return [] }

    let allCommitted = inboxEntries + metaEntries
    let prevCommittedEnd = inboxEntries
        .compactMap { $0.endTs ?? $0.ts }
        .filter { $0 < entryStartTs - 0.5 }
        .max()
    let lookbackStart = max(prevCommittedEnd ?? (entryStartTs - maxLookback), entryStartTs - maxLookback)
    let lookbackEnd = entryStartTs - 0.5
    guard lookbackEnd > lookbackStart + 0.5 else { return [] }

    let transcripts = loadTranscriptEntries(path: config.transcriptsPath, source: "mic", minEndTs: lookbackStart)
    let unmarked = transcripts.filter { seg in
        guard seg.endTs > lookbackStart && seg.startTs < lookbackEnd else { return false }
        for c in allCommitted {
            let cs = c.startTs ?? (c.ts - c.duration)
            let ce = c.endTs ?? c.ts
            if min(seg.endTs, ce) - max(seg.startTs, cs) >= 0.3 {
                return false
            }
        }
        return true
    }
    guard !unmarked.isEmpty else { return [] }

    struct Block {
        var startTs: Double
        var endTs: Double
        var texts: [String]
        var app: String
        var badges: [String]
        var policy: UnmarkedPolicy
        var matchedRuleTag: String?
    }
    var blocks: [Block] = []
    for seg in unmarked {
        let eval = evaluateContextRules(snapshot: seg.contextSnapshot, config: ctxCfg)
        if eval.policy == .suppress || eval.policy == .drop {
            continue
        }
        if var last = blocks.last,
           seg.startTs - last.endTs <= 5.0,
           last.policy == eval.policy,
           last.matchedRuleTag == eval.matchedRuleTag {
            last.endTs = max(last.endTs, seg.endTs)
            last.texts.append(seg.text)
            if last.app.isEmpty && !seg.app.isEmpty { last.app = seg.app }
            for b in eval.badges where !last.badges.contains(b) { last.badges.append(b) }
            blocks[blocks.count - 1] = last
        } else {
            blocks.append(Block(
                startTs: seg.startTs,
                endTs: seg.endTs,
                texts: [seg.text],
                app: seg.app,
                badges: eval.badges,
                policy: eval.policy,
                matchedRuleTag: eval.matchedRuleTag
            ))
        }
    }

    // Enforce max silence gap before the committed clip & drop trivial filler sighs
    let filtered = blocks.filter { b in
        let gap = max(0.0, entryStartTs - b.endTs)
        guard gap <= maxGap else { return false }
        let joined = b.texts.joined(separator: " ")
        if b.policy != .fold && isTrivialFillerSpeech(joined) {
            return false
        }
        return true
    }
    guard !filtered.isEmpty else { return [] }

    let recent = filtered.count > 3 ? Array(filtered.suffix(3)) : filtered
    return recent.map { b in
        let dur = max(0.1, b.endTs - b.startTs)
        let gap = max(0.0, entryStartTs - b.endTs)
        let badgeStr = formatContextBadges(app: b.app, badges: b.badges)
        let badgePart = badgeStr.isEmpty ? "" : "\(badgeStr), "
        let body: String
        if b.policy == .fold {
            let tagLabel = b.matchedRuleTag ?? "rule"
            body = "(folded by rule '\(tagLabel)' — inspect via agy-ptt --timeline)"
        } else {
            body = cleanHotSnippet(b.texts.joined(separator: " "), limit: 240)
        }
        return String(
            format: "[unmarked-asr] %@-%@ (%.1fs, %.0fs earlier, %@[%.2f..%.2f]): %@",
            formatLocalTime(b.startTs),
            formatLocalTime(b.endTs),
            dur,
            gap,
            badgePart,
            b.startTs,
            b.endTs,
            body
        )
    }
}

func emitWaitNextEntries(_ entries: [InboxEntry], config: Config) {
    let inboxEntries = loadAllInboxEntries(inboxPath: config.inboxPath)
    let metaEntries = loadAllInboxEntries(inboxPath: clipsMetaPath(outputDir: config.outputDir))

    for entry in entries {
        print(entry.path)
        guard !config.pathsOnly else { continue }

        let startTs = entry.startTs ?? (entry.ts - entry.duration)
        let endTs = entry.endTs ?? entry.ts
        let (activityLines, preferredFrameTs) = loadHotScreenEvents(fromTs: startTs, toTs: endTs)

        var framePath: String? = nil
        var asrText: String? = nil
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            framePath = extractHotFrame(at: preferredFrameTs)
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            asrText = runHotAsrPreview(entry: entry, startTs: startTs, endTs: endTs, config: config)
            group.leave()
        }

        _ = group.wait(timeout: .now() + 3.5)

        for line in activityLines {
            print(line)
        }
        if let fp = framePath {
            print("[frame] \(fp)")
        }
        if let txt = asrText {
            print("[asr] \(txt)")
        }
        let priorLines = findUnmarkedPriorSpeechLines(
            entryStartTs: startTs,
            config: config,
            inboxEntries: inboxEntries,
            metaEntries: metaEntries
        )
        for pLine in priorLines {
            print(pLine)
        }
    }
    fflush(stdout)
}

func runWaitNext(config: Config) {
    ensureInboxExists(at: config.inboxPath)
    let immediate = drainNewInboxEntries(inboxPath: config.inboxPath, sessionId: config.sessionId)
    if !immediate.isEmpty {
        emitWaitNextEntries(immediate, config: config)
        return
    }

    fputs("Waiting for next clip in \(config.inboxPath) (session: \(config.sessionId))...\n", stderr)

    let queue = DispatchQueue(label: "agy-ptt.watcher")
    var finished = false
    let finishWith: ([InboxEntry]) -> Void = { entries in
        guard !finished else { return }
        finished = true
        emitWaitNextEntries(entries, config: config)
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
        let entries = drainNewInboxEntries(inboxPath: config.inboxPath, sessionId: config.sessionId)
        if !entries.isEmpty { finishWith(entries) }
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

func fastFileSize(at path: String) -> UInt64 {
    var st = stat()
    guard stat(path, &st) == 0 else { return 0 }
    return st.st_size > 0 ? UInt64(st.st_size) : 0
}

func listRingChunks(ringDir: String, minStartTs: Double? = nil) -> [RingChunk] {
    guard let dir = opendir(ringDir) else { return [] }
    defer { closedir(dir) }

    var rawItems: [(ms: Int64, name: String)] = []
    while let entry = readdir(dir) {
        let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                String(cString: $0)
            }
        }
        guard name.hasSuffix(".pcm") else { continue }
        let stem = String(name.dropLast(4))
        guard let ms = Int64(stem) else { continue }
        if let minTs = minStartTs, Double(ms) / 1000.0 < minTs {
            continue
        }
        rawItems.append((ms: ms, name: name))
    }
    rawItems.sort { $0.ms < $1.ms }

    var chunks: [RingChunk] = []
    chunks.reserveCapacity(rawItems.count)
    for item in rawItems {
        let fullPath = ringDir + "/" + item.name
        let bytes = Int(fastFileSize(at: fullPath))
        let samples = bytes / 2
        if samples > 0 {
            chunks.append(RingChunk(url: URL(fileURLWithPath: fullPath), startTs: Double(item.ms) / 1000.0, sampleCount: samples))
        }
    }
    return chunks
}

func ringBoundsFast(ringDir: String) -> (oldest: Double, newest: Double)? {
    guard let dir = opendir(ringDir) else { return nil }
    defer { closedir(dir) }
    var minMs: Int64? = nil
    var maxMs: Int64? = nil
    var maxName: String? = nil

    while let entry = readdir(dir) {
        let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                String(cString: $0)
            }
        }
        guard name.hasSuffix(".pcm") else { continue }
        let stem = String(name.dropLast(4))
        guard let ms = Int64(stem) else { continue }
        if minMs == nil || ms < minMs! { minMs = ms }
        if maxMs == nil || ms > maxMs! {
            maxMs = ms
            maxName = name
        }
    }
    guard let oldestMs = minMs, let newestMs = maxMs, let newestName = maxName else { return nil }
    let bytes = Int(fastFileSize(at: ringDir + "/" + newestName))
    let samples = bytes / 2
    guard samples > 0 else { return nil }
    return (Double(oldestMs) / 1000.0, Double(newestMs) / 1000.0 + Double(samples) / kSampleRate)
}

func readRingSamples(ringDir: String, fromTs: Double, toTs: Double) -> [Int16] {
    guard toTs > fromTs else { return [] }
    let totalSamples = Int(((toTs - fromTs) * kSampleRate).rounded())
    guard totalSamples > 0 else { return [] }

    var output = [Int16](repeating: 0, count: totalSamples)
    let chunks = listRingChunks(ringDir: ringDir, minStartTs: fromTs - kChunkSeconds - 2.0)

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
    systemSamples: [Int16]? = nil,
    windowStart: Double,
    windowEnd: Double,
    preRoll: Double,
    postRoll: Double
) -> (Double, Double)? {
    let micRMS = computeFrameRMS(samples: samples)
    guard !micRMS.isEmpty else { return nil }

    func detectBounds(rms: [Double], maxMergeGapFrames: Int = 120) -> (Double, Double)? {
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

        // Keep the trailing speech group: merge clusters separated by <= maxMergeGapFrames
        // so natural thinking pauses mid-thought stay intact.
        var chosenStart = usable.last!.startFrame
        let chosenEnd = usable.last!.endFrame
        for c in usable.dropLast().reversed() {
            let gapFrames = chosenStart - c.endFrame
            if gapFrames <= maxMergeGapFrames {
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

    // Dual-track speaker-bleed suppression using time-aligned system-ring audio
    // (preserves full Bluetooth/speaker playback quality without Apple Voice Processing IO)
    if let sysSamples = systemSamples, !sysSamples.isEmpty {
        let rawSysRMS = computeFrameRMS(samples: sysSamples)
        let n = micRMS.count
        var sysRMS = [Double](repeating: 0.0, count: n)
        let copyN = min(n, rawSysRMS.count)
        for i in 0..<copyN { sysRMS[i] = rawSysRMS[i] }

        // Causal system-audio envelope: speaker sound reaches mic ~0..100ms after digital playback
        var causalSys = [Double](repeating: 0.0, count: n)
        var ratios: [Double] = []
        ratios.reserveCapacity(n)
        for i in 0..<n {
            let prev = i > 0 ? sysRMS[i - 1] * 0.85 : 0.0
            let env = max(sysRMS[i], prev)
            causalSys[i] = env
            if env > 0.015 && micRMS[i] > 0.002 {
                ratios.append(micRMS[i] / env)
            }
        }

        if ratios.count >= 5 {
            ratios.sort()
            let p50 = ratios[ratios.count / 2]
            let p85 = ratios[Int(Double(ratios.count - 1) * 0.85)]
            let bleedGain = min(max(max(p50 * 1.45, p85 * 1.15), 0.05), 2.0)

            var effRMS = [Double](repeating: 0.0, count: n)
            for i in 0..<n {
                effRMS[i] = max(0.0, micRMS[i] - bleedGain * causalSys[i])
            }

            if let suppressedBounds = detectBounds(rms: effRMS, maxMergeGapFrames: 50) {
                return suppressedBounds
            }

            // Graceful fallback if user spoke very softly over loud playback:
            // fall back to the last 10s of raw mic / raw VAD so an intentional tap is never dropped.
            if let rawBounds = detectBounds(rms: micRMS) {
                let fbStart = max(rawBounds.0, windowEnd - 10.0)
                if rawBounds.1 - fbStart >= 0.25 {
                    return (fbStart, rawBounds.1)
                }
                return rawBounds
            }
            let tailFrames = min(n, 100)
            let tailPeak = micRMS.suffix(tailFrames).max() ?? 0.0
            if tailPeak >= 0.0032 {
                let fbStart = max(windowStart, windowEnd - 10.0)
                if windowEnd - fbStart >= 0.25 {
                    return (fbStart, windowEnd)
                }
            }
            return nil
        }
    }

    return detectBounds(rms: micRMS)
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

func ringSourceBounds(config: Config) -> (oldest: Double, newest: Double)? {
    switch config.audioSource {
    case .mic:
        let chunks = listRingChunks(ringDir: config.ringDir)
        guard let first = chunks.first, let last = chunks.last else { return nil }
        return (first.startTs, last.endTs)
    case .system:
        let chunks = listRingChunks(ringDir: config.systemRingDir)
        guard let first = chunks.first, let last = chunks.last else { return nil }
        return (first.startTs, last.endTs)
    case .mix:
        let mic = listRingChunks(ringDir: config.ringDir)
        let sys = listRingChunks(ringDir: config.systemRingDir)
        let allStarts = [mic.first?.startTs, sys.first?.startTs].compactMap { $0 }
        let allEnds = [mic.last?.endTs, sys.last?.endTs].compactMap { $0 }
        guard let oldest = allStarts.min(), let newest = allEnds.max(), newest > oldest else { return nil }
        return (oldest, newest)
    }
}

func readSourceSamples(config: Config, fromTs: Double, toTs: Double) -> [Int16] {
    switch config.audioSource {
    case .mic:
        return readRingSamples(ringDir: config.ringDir, fromTs: fromTs, toTs: toTs)
    case .system:
        return readRingSamples(ringDir: config.systemRingDir, fromTs: fromTs, toTs: toTs)
    case .mix:
        let mic = readRingSamples(ringDir: config.ringDir, fromTs: fromTs, toTs: toTs)
        let sys = readRingSamples(ringDir: config.systemRingDir, fromTs: fromTs, toTs: toTs)
        let count = max(mic.count, sys.count)
        guard count > 0 else { return [] }
        var mixed = [Int16](repeating: 0, count: count)
        for i in 0..<count {
            let a = i < mic.count ? Int32(mic[i]) : 0
            let b = i < sys.count ? Int32(sys[i]) : 0
            mixed[i] = Int16(clamping: a + b)
        }
        return mixed
    }
}

func runTimeline(config: Config) {
    guard let (oldestStart, newestEnd) = ringSourceBounds(config: config) else {
        let dirDesc = config.audioSource == .system ? config.systemRingDir : config.ringDir
        print("Ring buffer [\(config.audioSource.rawValue)] is empty (no chunks in \(dirDesc)).")
        return
    }
    let windowEnd = newestEnd
    let windowStart = max(oldestStart, windowEnd - config.lastSeconds)
    let samples = readSourceSamples(config: config, fromTs: windowStart, toTs: windowEnd)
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
    var transcripts: [TranscriptEntry] = []
    if config.audioSource == .mic {
        if readAsrDaemonPid() != nil {
            _ = queryWarmAsrSocket(
                payload: [
                    "op": "flush_range",
                    "start_ts": max(windowStart, windowEnd - 25.0),
                    "end_ts": windowEnd,
                    "source": "mic",
                    "only_active": true,
                ],
                timeoutSeconds: 0.45
            )
        }
        transcripts = loadTranscriptEntries(path: config.transcriptsPath, source: "mic", minEndTs: windowStart - 0.5)
    }
    let bufferDuration = windowEnd - oldestStart
    let srcTag = config.audioSource == .mic ? "" : " [\(config.audioSource.rawValue)]"

    print(String(
        format: "Ring timeline%@: %@ -> %@ (showing last %.0fs; total buffered: %.0fs, threshold: %.1f dBFS)",
        srcTag,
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

    let ctxCfg = loadAudioContextConfig()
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

        let matched = transcripts.isEmpty ? [] : transcripts.filter { seg in
            min(seg.endTs, eTs) - max(seg.startTs, sTs) >= 0.2
        }
        var spanApp = ""
        var spanBadges: [String] = []
        for seg in matched {
            if spanApp.isEmpty && !seg.app.isEmpty { spanApp = seg.app }
            let eval = evaluateContextRules(snapshot: seg.contextSnapshot, config: ctxCfg)
            for b in eval.badges where !spanBadges.contains(b) {
                spanBadges.append(b)
            }
        }
        let ctxSuffixStr = formatContextBadges(app: spanApp, badges: spanBadges)
        let ctxSuffix = ctxSuffixStr.isEmpty ? "" : "  \(ctxSuffixStr)"

        let sliceRMS = Array(rms[sp.startFrame...min(sp.endFrame, rms.count - 1)])
        let wave = asciiWaveform(rmsFrames: sliceRMS, width: 20).padding(toLength: 20, withPad: " ", startingAt: 0)
        print(String(
            format: "  #%d  %@ - %@  (%4.1fs)  [%.2f..%.2f]  %@  %@%@",
            idx + 1,
            formatLocalTime(sTs),
            formatLocalTime(eTs),
            dur,
            sTs,
            eTs,
            wave,
            status,
            ctxSuffix
        ))

        if !matched.isEmpty {
            let joined = cleanHotSnippet(matched.map { $0.text }.joined(separator: " "), limit: 360)
            if !joined.isEmpty {
                print("      [asr] \(joined)")
            }
        }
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
    guard let (oldestStart, newestEnd) = ringSourceBounds(config: config) else {
        let dirDesc = config.audioSource == .system ? config.systemRingDir : config.ringDir
        print("Ring buffer [\(config.audioSource.rawValue)] is empty (no chunks in \(dirDesc)).")
        return
    }
    let windowEnd = newestEnd
    let windowStart = max(oldestStart, windowEnd - config.lastSeconds)
    let samples = readSourceSamples(config: config, fromTs: windowStart, toTs: windowEnd)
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

    // Fast path: reuse warm resident ASR daemon when active and backend matches
    if config.asrBackend != .apple,
       let ping = queryWarmAsrSocket(payload: ["op": "ping"], timeoutSeconds: 0.35),
       (ping["ok"] as? Bool) == true {
        let daemonBackend = (ping["backend"] as? String ?? backend.rawValue)
        if config.asrBackend == .auto || config.asrBackend.rawValue == daemonBackend {
            var epTimes: [(Double, Double)] = []
            var epTexts: [String] = []
            var epEvents: [String] = []
            var warmOK = true

            for ep in usable {
                let sTs = max(windowStart, windowStart + Double(ep.startFrame) * 0.1 - 0.35)
                let eTs = min(windowEnd, windowStart + Double(ep.endFrame + 1) * 0.1 + 0.35)
                epTimes.append((sTs, eTs))
                if let resp = queryWarmAsrSocket(
                    payload: [
                        "op": "flush_range",
                        "start_ts": sTs,
                        "end_ts": eTs,
                        "source": config.audioSource.rawValue,
                    ],
                    timeoutSeconds: 6.0
                ), (resp["ok"] as? Bool) == true {
                    epTexts.append((resp["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
                    epEvents.append(resp["event"] as? String ?? "")
                } else {
                    warmOK = false
                    break
                }
            }

            if warmOK {
                let inbox = loadAllInboxEntries(inboxPath: config.inboxPath)
                let elapsed = Date().timeIntervalSince(t0)
                let srcTag = config.audioSource == .mic ? "" : " [\(config.audioSource.rawValue)]"
                print(String(
                    format: "Audio thumbnails%@: %@ -> %@ (backend: %@-warm, %d episodes, %.2fs total)",
                    srcTag, formatLocalTime(windowStart), formatLocalTime(windowEnd), daemonBackend, usable.count, elapsed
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
                    let ev = epEvents[idx]
                    let tagStr = (!ev.isEmpty && ev != "Speech" && ev != "Event_UNK") ? "[\(ev)] " : ""
                    let preview = epTexts[idx].isEmpty ? "(non-speech / quiet)" : epTexts[idx]
                    let paddedStatus = status.padding(toLength: 9, withPad: " ", startingAt: 0)
                    print(String(
                        format: "  #%d  %@ - %@ (%4.1fs) [%.1f..%.1f] %@ %@%@",
                        idx + 1, formatLocalTime(sTs), formatLocalTime(eTs), eTs - sTs, sTs, eTs,
                        paddedStatus, tagStr, preview
                    ))
                }
                return
            }
        }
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
    let srcTag = config.audioSource == .mic ? "" : " [\(config.audioSource.rawValue)]"
    print(String(
        format: "Audio thumbnails%@: %@ -> %@ (backend: %@, %d episodes, %.2fs total)",
        srcTag, formatLocalTime(windowStart), formatLocalTime(windowEnd), backend.rawValue, usable.count, elapsed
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
    guard let (oldestStart, newestEnd) = ringSourceBounds(config: config) else {
        fputs("❌ Ring buffer [\(config.audioSource.rawValue)] is empty.\n", stderr)
        exit(1)
    }
    let toTs = min(config.toTs ?? newestEnd, newestEnd)
    let fromTs = max(config.fromTs ?? (toTs - config.lastSeconds), oldestStart)
    guard toTs > fromTs else {
        fputs("❌ Invalid slice range: from=\(fromTs) to=\(toTs)\n", stderr)
        exit(1)
    }

    let samples = readSourceSamples(config: config, fromTs: fromTs, toTs: toTs)
    let ext = config.useWav ? "wav" : "m4a"
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "yyyyMMdd-HHmmss-SSS"
    let srcPrefix = config.audioSource == .mic ? "slice" : "slice-\(config.audioSource.rawValue)"
    let filename = "\(srcPrefix)-\(df.string(from: Date(timeIntervalSince1970: fromTs))).\(ext)"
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
    private var engine = AVAudioEngine()
    private let writeQueue = DispatchQueue(label: "agy-ptt.ring-writer")
    private var currentHandle: FileHandle?
    private var currentChunkSamples: Int = 0
    private var lastCommitTs: Double = Date().timeIntervalSince1970
    private var pressTs: Double? = nil
    private var pendingRestartWork: DispatchWorkItem?
    private var isAsleep: Bool = false
    private var observers: [NSObjectProtocol] = []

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
        excludeFromBackup(path: config.ringDir)
        ensureInboxExists(at: config.inboxPath)
        installResilienceObservers()
    }

    private func installResilienceObservers() {
        let cfgObs = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            if let obj = note.object as AnyObject?, obj !== self.engine { return }
            if self.isAsleep { return }
            self.scheduleEngineRestart(reason: "audio device/config change", delay: 0.6)
        }
        observers.append(cfgObs)

        let sleepObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isAsleep = true
            self.pendingRestartWork?.cancel()
            self.pendingRestartWork = nil
            self.tearDownEngine()
            print("💤 [sleep] Audio ring paused for system sleep")
            fflush(stdout)
        }
        observers.append(sleepObs)

        let wakeObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isAsleep = false
            if let tap = globalEventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            self.scheduleEngineRestart(reason: "system wake", delay: 0.6)
        }
        observers.append(wakeObs)
    }

    private func tearDownEngine() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine.reset()
    }

    func scheduleEngineRestart(reason: String, delay: TimeInterval = 0.6) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingRestartWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.restartEngine(reason: reason, attempt: 1)
            }
            self.pendingRestartWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func restartEngine(reason: String, attempt: Int) {
        guard !isAsleep else { return }
        tearDownEngine()
        engine = AVAudioEngine()
        do {
            try startEngine(resetLastCommit: false)
            if let tap = globalEventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            print("🔄 Audio engine recovered (\(reason), attempt \(attempt))")
            fflush(stdout)
        } catch {
            let maxAttempts = 10
            fputs("⚠️  Audio engine restart failed (\(reason), attempt \(attempt)/\(maxAttempts)): \(error.localizedDescription)\n", stderr)
            if attempt < maxAttempts {
                let backoff = min(10.0, 0.8 * pow(1.7, Double(attempt - 1)))
                let work = DispatchWorkItem { [weak self] in
                    self?.restartEngine(reason: reason, attempt: attempt + 1)
                }
                pendingRestartWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + backoff, execute: work)
            }
        }
    }

    func startEngine(resetLastCommit: Bool = true) throws {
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
        if resetLastCommit {
            lastCommitTs = Date().timeIntervalSince1970
        }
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
                let systemSamples = readRingSamples(ringDir: self.config.systemRingDir, fromTs: windowStart, toTs: windowEnd)
                guard let (s, e) = trimSpeechBounds(
                    samples: rawSamples,
                    systemSamples: systemSamples,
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
    // so browsing Chrome or other apps never hijacks voice input.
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
var globalHotkey: CustomHotkey = .defaultRightCommand
var globalEventTap: CFMachPort?
var globalSigUsr1Source: DispatchSourceSignal?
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

    let hk = globalHotkey

    if hk.isModifierOnly {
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
        if keyCode == hk.keyCode {
            guard let flagMask = modifierFlagMask(for: hk.keyCode) else {
                return Unmanaged.passUnretained(event)
            }
            let pressed = event.flags.contains(flagMask)
            if pressed && !keyIsDown {
                let otherMods = event.flags.intersection(kNormalizedModifierMask).subtracting(flagMask)
                if !otherMods.isEmpty {
                    return Unmanaged.passUnretained(event)
                }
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
        } else if keyIsDown {
            // Another modifier was pressed while holding our lone modifier trigger -> shortcut combo
            keyComboCancelled = true
        }
        return Unmanaged.passUnretained(event)
    } else {
        // Non-modifier key or modifier+key combo (e.g. ⌥ Space, ⌃⇧V, F6): swallow matched events cleanly
        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let normFlags = event.flags.intersection(kNormalizedModifierMask).rawValue
            if keyCode == hk.keyCode && normFlags == hk.modifiers {
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if !isRepeat && !keyIsDown {
                    keyIsDown = true
                    keyComboCancelled = false
                    if let ring = globalRingDaemon {
                        ring.handleKeyDown()
                    } else if let rec = globalRecorder {
                        audioQueue.async { rec.start() }
                    }
                }
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .keyUp {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == hk.keyCode && keyIsDown {
                keyIsDown = false
                if let ring = globalRingDaemon {
                    ring.handleKeyUp()
                } else if let rec = globalRecorder {
                    audioQueue.async { rec.stop() }
                }
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        return Unmanaged.passUnretained(event)
    }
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

func installEventTap(for hotkey: CustomHotkey) -> CFMachPort? {
    globalHotkey = hotkey
    let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        | CGEventMask(1 << CGEventType.keyDown.rawValue)
        | CGEventMask(1 << CGEventType.keyUp.rawValue)
    let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: mask,
        callback: eventTapCallback,
        userInfo: nil
    ) ?? CGEvent.tapCreate(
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

func installHotkeyReloadSignal() {
    signal(SIGUSR1, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    src.setEventHandler {
        let next = loadHotkeyConfig()
        globalHotkey = next
        keyIsDown = false
        keyComboCancelled = false
        globalRingDaemon?.cancelKeyDown()
        print("⌨️  [SIGUSR1] Reloaded voice hotkey: \(next.label) (keyCode=\(next.keyCode), mods=\(next.modifiers), modOnly=\(next.isModifierOnly))")
        fflush(stdout)
    }
    src.resume()
    globalSigUsr1Source = src
}

// MARK: - Warm Resident Background ASR Daemon (--asr-daemon)

final class WarmAsrDaemon {
    let config: Config
    let runtime: LocalSherpaRuntime
    private var ctx: OpaquePointer?
    private var sherpaVersion: String = "unknown"
    private let asrQueue = DispatchQueue(label: "agy-ptt.asr", qos: .utility)

    private var entries: [TranscriptEntry] = []
    private var appendsSinceCompact: Int = 0
    private var scanCursorTs: Double = 0
    private var initialCoverageStartTs: Double = Date().timeIntervalSince1970
    private var isAsleep: Bool = false

    // Rolling 60s RMS history (100ms frames) for adaptive threshold & causal speaker-bleed suppression
    private var micHistory: [Double] = []
    private var sysHistory: [Double] = []
    private var prevSysRMS: Double = 0.0
    private var cachedBleedGain: Double = 0.0
    private var cachedThreshold: Double = 0.0068
    private var ticksSinceThresholdUpdate: Int = 99

    // Streaming VAD utterance state
    private struct ActiveUtterance {
        var startTs: Double
        var lastActiveTs: Double
        var activeFrames: Int
        var silentFrames: Int
        var minDipTs: Double
        var minDipRMS: Double
        var context: WindowContextSnapshot
        var lastContextSampleTs: Double
    }
    private var activeUtterance: ActiveUtterance? = nil
    private let contextCollector = WindowContextCollector()

    private var scanTimer: DispatchSourceTimer?
    private var listenFd: Int32 = -1
    private var socketSource: DispatchSourceRead?
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?
    private var observers: [NSObjectProtocol] = []

    init(config: Config, runtime: LocalSherpaRuntime) {
        self.config = config
        self.runtime = runtime
        let dir = (config.transcriptsPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    func start() throws {
        let t0 = Date()
        let backendCode: Int32 = (runtime.backend == .sensevoice) ? 1 : 2
        var errBuf = [CChar](repeating: 0, count: 1024)
        let handle = agy_sherpa_create(
            runtime.libDir,
            backendCode,
            runtime.modelPath,
            runtime.tokensPath,
            3,
            &errBuf,
            Int32(errBuf.count)
        )
        guard let handle else {
            let errMsg = String(cString: errBuf)
            throw NSError(domain: "agy-ptt-asr", code: 1, userInfo: [NSLocalizedDescriptionKey: errMsg])
        }
        ctx = handle
        if let vPtr = agy_sherpa_version(handle) {
            sherpaVersion = String(cString: vPtr)
        }

        let loadElapsed = Date().timeIntervalSince(t0)
        contextCollector.updateFrontmost(app: NSWorkspace.shared.frontmostApplication)
        loadExistingTranscripts()
        initializeCursorFromRing()
        try startSocketServer()
        installObserversAndSignals()
        startScanTimer()

        print(String(
            format: "🔥 agy-ptt warm ASR ready (backend: %@, sherpa %@, loaded in %.2fs, %d cached segments)",
            runtime.backend.rawValue,
            sherpaVersion,
            loadElapsed,
            entries.count
        ))
        print("   Socket:      \(asrSocketPath())")
        print("   Transcripts: \(config.transcriptsPath)")
        fflush(stdout)

        // Kick off an immediate backfill scan of recent ring audio
        asrQueue.async { [weak self] in
            self?.scanNewRingAudio(forceFlushUpTo: nil)
        }
    }

    private func loadExistingTranscripts() {
        let now = Date().timeIntervalSince1970
        let loaded = loadTranscriptEntries(path: config.transcriptsPath, source: "mic", minEndTs: now - 1800.0)
        entries = loaded.count > 500 ? Array(loaded.suffix(500)) : loaded
        if FileManager.default.fileExists(atPath: config.transcriptsPath) {
            excludeFromBackup(path: config.transcriptsPath)
        }
    }

    private func initializeCursorFromRing() {
        let chunks = listRingChunks(ringDir: config.ringDir)
        guard let first = chunks.first, let last = chunks.last else {
            let now = Date().timeIntervalSince1970
            scanCursorTs = now
            initialCoverageStartTs = entries.first?.startTs ?? now
            return
        }
        let oldest = first.startTs
        let newest = last.endTs
        if let lastCached = entries.last, lastCached.endTs >= oldest {
            scanCursorTs = max(oldest, min(newest, lastCached.endTs))
            initialCoverageStartTs = min(entries.first?.startTs ?? scanCursorTs, scanCursorTs)
        } else {
            scanCursorTs = max(oldest, newest - 120.0)
            initialCoverageStartTs = scanCursorTs
        }
    }

    private func startSocketServer() throws {
        let path = asrSocketPath()
        _ = unlink(path)
        guard var addr = makeUnixSockAddr(path: path) else {
            throw NSError(domain: "agy-ptt-asr", code: 2, userInfo: [NSLocalizedDescriptionKey: "Socket path too long: \(path)"])
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "agy-ptt-asr", code: 3, userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
        }
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            close(fd)
            throw NSError(domain: "agy-ptt-asr", code: 4, userInfo: [NSLocalizedDescriptionKey: "bind(\(path)) failed (errno \(errno))"])
        }
        _ = chmod(path, 0o600)
        guard listen(fd, 8) == 0 else {
            close(fd)
            _ = unlink(path)
            throw NSError(domain: "agy-ptt-asr", code: 5, userInfo: [NSLocalizedDescriptionKey: "listen() failed"])
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        listenFd = fd

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: asrQueue)
        src.setEventHandler { [weak self] in
            self?.acceptPendingClients()
        }
        src.setCancelHandler {
            close(fd)
        }
        src.resume()
        socketSource = src
    }

    private func installObserversAndSignals() {
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: asrQueue)
        termSrc.setEventHandler { [weak self] in self?.shutdownAndExit() }
        termSrc.resume()
        sigTermSource = termSrc

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: asrQueue)
        intSrc.setEventHandler { [weak self] in self?.shutdownAndExit() }
        intSrc.resume()
        sigIntSource = intSrc

        let sleepObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.asrQueue.async {
                self?.isAsleep = true
                self?.activeUtterance = nil
            }
        }
        observers.append(sleepObs)

        let wakeObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.asrQueue.async {
                self?.isAsleep = false
            }
        }
        observers.append(wakeObs)

        let appActObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.contextCollector.updateFrontmost(app: app ?? NSWorkspace.shared.frontmostApplication)
        }
        observers.append(appActObs)
    }

    private func shutdownAndExit() {
        scanTimer?.cancel()
        scanTimer = nil
        socketSource?.cancel()
        socketSource = nil
        _ = unlink(asrSocketPath())
        if let pid = readAsrDaemonPid(), pid == getpid() {
            try? FileManager.default.removeItem(atPath: kAsrDaemonPidPath)
        }
        if let h = ctx {
            agy_sherpa_destroy(h)
            ctx = nil
        }
        exit(0)
    }

    private func startScanTimer() {
        let timer = DispatchSource.makeTimerSource(queue: asrQueue)
        timer.schedule(deadline: .now() + .milliseconds(1000), repeating: .milliseconds(1000), leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            self?.scanNewRingAudio(forceFlushUpTo: nil)
        }
        timer.resume()
        scanTimer = timer
    }

    private func decodeSamplesWarm(_ samples: [Int16]) -> AsrResult {
        guard let h = ctx, samples.count >= Int(0.15 * kSampleRate) else {
            return AsrResult(text: "")
        }
        let maxChunkSamples = Int(22.0 * kSampleRate)
        var texts: [String] = []
        var detectedLang = ""
        var detectedEvent = ""

        var offset = 0
        while offset < samples.count {
            let hi = min(samples.count, offset + maxChunkSamples)
            let sliceCount = hi - offset
            if sliceCount < Int(0.20 * kSampleRate) && !texts.isEmpty { break }

            var res = AgySherpaDecodeResult()
            let rc: Int32 = samples.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return -1 }
                return agy_sherpa_decode_int16(h, base.advanced(by: offset), Int32(sliceCount), Int32(kSampleRate), &res)
            }
            if rc == 0 {
                let rawText = res.text.map { String(cString: $0) } ?? ""
                let cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { texts.append(cleaned) }
                if detectedLang.isEmpty, let lp = res.lang {
                    detectedLang = cleanSherpaTag(String(cString: lp))
                }
                if let ep = res.event {
                    let ev = cleanSherpaTag(String(cString: ep))
                    if !ev.isEmpty && ev != "Event_UNK" {
                        if detectedEvent.isEmpty || detectedEvent == "Speech" {
                            detectedEvent = ev
                        }
                    }
                }
            }
            agy_sherpa_free_result(&res)
            offset = hi
        }
        return AsrResult(text: texts.joined(separator: " "), lang: detectedLang, event: detectedEvent)
    }

    private func sampleContextForTimestamp(_ ts: Double) -> WindowContextSnapshot {
        if abs(Date().timeIntervalSince1970 - ts) <= 6.0 {
            return contextCollector.captureSnapshot()
        }
        return lookupHistoricalFrontmostContext(fromTs: ts - 1.0, toTs: ts + 1.0)
    }

    private func appendTranscript(
        startTs: Double,
        endTs: Double,
        result: AsrResult,
        context: WindowContextSnapshot = .empty,
        tags: [String] = []
    ) {
        let cleaned = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, endTs > startTs else { return }

        // Avoid duplicate overlapping segments (>= 80% already covered)
        let dur = endTs - startTs
        for existing in entries.suffix(30) {
            let ov = min(existing.endTs, endTs) - max(existing.startTs, startTs)
            if ov >= dur * 0.80 { return }
        }

        let entry = TranscriptEntry(
            ts: Date().timeIntervalSince1970,
            startTs: startTs,
            endTs: endTs,
            duration: dur,
            source: "mic",
            backend: runtime.backend.rawValue,
            lang: result.lang,
            event: result.event.isEmpty ? "Speech" : result.event,
            text: cleaned,
            app: context.app,
            bundleId: context.bundleId,
            window: context.window,
            overlays: context.overlays,
            tags: tags
        )
        entries.append(entry)
        entries.sort { $0.startTs < $1.startTs }

        guard let line = serializeTranscriptEntry(entry),
              let data = (line + "\n").data(using: .utf8) else { return }

        let fm = FileManager.default
        if !fm.fileExists(atPath: config.transcriptsPath) {
            fm.createFile(atPath: config.transcriptsPath, contents: Data())
            excludeFromBackup(path: config.transcriptsPath)
        }
        if let fh = FileHandle(forWritingAtPath: config.transcriptsPath) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
        }

        appendsSinceCompact += 1
        if appendsSinceCompact >= 50 && entries.count > 600 {
            compactTranscripts()
        }
    }

    private func compactTranscripts() {
        appendsSinceCompact = 0
        let cutoff = Date().timeIntervalSince1970 - 1800.0
        var kept = entries.filter { $0.endTs >= cutoff }
        if kept.count > 500 {
            kept = Array(kept.suffix(500))
        }
        entries = kept
        var out = ""
        out.reserveCapacity(kept.count * 128)
        for e in kept {
            if let line = serializeTranscriptEntry(e) {
                out.append(line)
                out.append("\n")
            }
        }
        try? out.write(toFile: config.transcriptsPath, atomically: true, encoding: .utf8)
        excludeFromBackup(path: config.transcriptsPath)
    }

    private func finalizeUtterance(startTs: Double, endTs: Double, context: WindowContextSnapshot) {
        guard endTs - startTs >= 0.25 else { return }
        let ctxCfg = loadAudioContextConfig()
        let eval = evaluateContextRules(snapshot: context, config: ctxCfg)
        if eval.policy == .drop { return }
        let samples = readRingSamples(ringDir: config.ringDir, fromTs: startTs, toTs: endTs)
        guard !samples.isEmpty else { return }
        let res = decodeSamplesWarm(samples)
        appendTranscript(startTs: startTs, endTs: endTs, result: res, context: context, tags: eval.tags)
    }

    private func currentBleedGainAndThreshold() -> (bleedGain: Double, threshold: Double) {
        ticksSinceThresholdUpdate += 1
        if ticksSinceThresholdUpdate < 5 && !micHistory.isEmpty {
            return (cachedBleedGain, cachedThreshold)
        }
        ticksSinceThresholdUpdate = 0

        let count = min(micHistory.count, sysHistory.count)
        guard count > 0 else { return (0.0, 0.0068) }

        var ratios: [Double] = []
        var bleedGain = 0.0
        for i in 0..<count {
            let prev = i > 0 ? sysHistory[i - 1] * 0.85 : 0.0
            let env = max(sysHistory[i], prev)
            if env > 0.015 && micHistory[i] > 0.002 {
                ratios.append(micHistory[i] / env)
            }
        }
        if ratios.count >= 5 {
            ratios.sort()
            let p50 = ratios[ratios.count / 2]
            let p85 = ratios[Int(Double(ratios.count - 1) * 0.85)]
            bleedGain = min(max(max(p50 * 1.45, p85 * 1.15), 0.05), 2.0)
        }

        let baseThresh: Double
        if bleedGain > 0 {
            var eff = [Double](repeating: 0.0, count: count)
            for i in 0..<count {
                let prev = i > 0 ? sysHistory[i - 1] * 0.85 : 0.0
                let env = max(sysHistory[i], prev)
                eff[i] = max(0.0, micHistory[i] - bleedGain * env)
            }
            baseThresh = adaptiveSpeechThreshold(rmsFrames: eff)
        } else {
            baseThresh = adaptiveSpeechThreshold(rmsFrames: micHistory)
        }
        // Use a slightly firmer floor (~-43.4 dBFS) for continuous background VAD so
        // ambient room hum / keyboard clicks do not trigger false SenseVoice decodes;
        // explicit hotkey commits still fall back to direct decode if whisper-quiet.
        cachedBleedGain = bleedGain
        cachedThreshold = max(baseThresh * 1.35, 0.0068)
        return (cachedBleedGain, cachedThreshold)
    }

    private func scanNewRingAudio(forceFlushUpTo: Double?) {
        if forceFlushUpTo == nil {
            if isAsleep || FileManager.default.fileExists(atPath: "/tmp/agy-screen-paused") {
                return
            }
        }

        guard let (oldest, newest) = ringBoundsFast(ringDir: config.ringDir) else { return }

        if scanCursorTs < oldest {
            scanCursorTs = oldest
            activeUtterance = nil
        }

        // Process newly written audio in 100ms-aligned batches (max 15s per batch)
        while newest - scanCursorTs >= 0.10 {
            let avail = newest - scanCursorTs
            let batchDur = min(15.0, floor(avail * 10.0) / 10.0)
            guard batchDur >= 0.10 else { break }

            let batchStart = scanCursorTs
            let batchEnd = batchStart + batchDur
            let micSamples = readRingSamples(ringDir: config.ringDir, fromTs: batchStart, toTs: batchEnd)
            let sysSamples = readRingSamples(ringDir: config.systemRingDir, fromTs: batchStart, toTs: batchEnd)

            let micRMS = computeFrameRMS(samples: micSamples)
            let rawSysRMS = sysSamples.isEmpty ? [] : computeFrameRMS(samples: sysSamples)
            let frameCount = micRMS.count

            for i in 0..<frameCount {
                let m = micRMS[i]
                let s = i < rawSysRMS.count ? rawSysRMS[i] : 0.0
                micHistory.append(m)
                sysHistory.append(s)
            }
            if micHistory.count > 600 {
                micHistory.removeFirst(micHistory.count - 600)
                sysHistory.removeFirst(sysHistory.count - 600)
            }

            let (bleedGain, threshold) = currentBleedGainAndThreshold()

            for i in 0..<frameCount {
                let frameTs = batchStart + Double(i) * 0.1
                let m = micRMS[i]
                let s = i < rawSysRMS.count ? rawSysRMS[i] : 0.0
                let causalSys = max(s, prevSysRMS * 0.85)
                prevSysRMS = s
                let eff = bleedGain > 0 ? max(0.0, m - bleedGain * causalSys) : m
                let isActive = eff >= threshold

                if isActive {
                    let nowWall = Date().timeIntervalSince1970
                    if var utt = activeUtterance {
                        utt.lastActiveTs = frameTs + 0.10
                        utt.activeFrames += 1
                        utt.silentFrames = 0
                        if nowWall - frameTs <= 6.0 && nowWall - utt.lastContextSampleTs >= 1.5 {
                            utt.context.merge(from: contextCollector.captureSnapshot())
                            utt.lastContextSampleTs = nowWall
                        }
                        let curDur = utt.lastActiveTs - utt.startTs
                        if curDur >= 16.0 && eff < utt.minDipRMS {
                            utt.minDipRMS = eff
                            utt.minDipTs = frameTs
                        }
                        if curDur >= 22.0 {
                            let splitTs = (utt.minDipTs > utt.startTs + 10.0) ? utt.minDipTs : (frameTs + 0.10)
                            finalizeUtterance(startTs: utt.startTs, endTs: min(newest, splitTs), context: utt.context)
                            let nextCtx = sampleContextForTimestamp(frameTs)
                            activeUtterance = ActiveUtterance(
                                startTs: splitTs,
                                lastActiveTs: frameTs + 0.10,
                                activeFrames: 1,
                                silentFrames: 0,
                                minDipTs: splitTs,
                                minDipRMS: Double.greatestFiniteMagnitude,
                                context: nextCtx,
                                lastContextSampleTs: nowWall
                            )
                        } else {
                            activeUtterance = utt
                        }
                    } else {
                        let preStart = max(oldest, frameTs - 0.30)
                        let initCtx = sampleContextForTimestamp(frameTs)
                        activeUtterance = ActiveUtterance(
                            startTs: preStart,
                            lastActiveTs: frameTs + 0.10,
                            activeFrames: 1,
                            silentFrames: 0,
                            minDipTs: preStart,
                            minDipRMS: Double.greatestFiniteMagnitude,
                            context: initCtx,
                            lastContextSampleTs: nowWall
                        )
                    }
                } else if var utt = activeUtterance {
                    utt.silentFrames += 1
                    let curDur = (frameTs + 0.10) - utt.startTs
                    if curDur >= 16.0 && eff < utt.minDipRMS {
                        utt.minDipRMS = eff
                        utt.minDipTs = frameTs
                    }
                    if utt.silentFrames >= 8 {
                        if utt.activeFrames >= 4 {
                            finalizeUtterance(startTs: utt.startTs, endTs: min(newest, utt.lastActiveTs + 0.25), context: utt.context)
                        }
                        activeUtterance = nil
                    } else if curDur >= 18.0 && utt.silentFrames >= 2 {
                        if utt.activeFrames >= 4 {
                            finalizeUtterance(startTs: utt.startTs, endTs: min(newest, frameTs + 0.10), context: utt.context)
                        }
                        activeUtterance = nil
                    } else {
                        activeUtterance = utt
                    }
                }
            }

            scanCursorTs = batchEnd
        }

        if let flushEnd = forceFlushUpTo, let utt = activeUtterance {
            if utt.activeFrames >= 2 {
                let endBound = min(newest, max(utt.lastActiveTs + 0.20, min(flushEnd, newest)))
                finalizeUtterance(startTs: utt.startTs, endTs: endBound, context: utt.context)
            }
            activeUtterance = nil
            scanCursorTs = max(scanCursorTs, min(newest, flushEnd))
        }
    }

    private func overlappingMicEntries(startTs: Double, endTs: Double) -> [TranscriptEntry] {
        entries.filter { seg in
            let ov = min(seg.endTs, endTs) - max(seg.startTs, startTs)
            let minNeed = min(0.25, max(0.10, (seg.endTs - seg.startTs) * 0.35))
            return ov >= minNeed
        }
    }

    private func hasNonTrivialSignal(_ samples: [Int16]) -> Bool {
        guard !samples.isEmpty else { return false }
        var peak: Int32 = 0
        let step = max(1, samples.count / 4000)
        var i = 0
        while i < samples.count {
            let v = abs(Int32(samples[i]))
            if v > peak { peak = v }
            if peak >= 80 { return true }
            i += step
        }
        return peak >= 80
    }

    private func handleFlushRange(req: [String: Any]) -> [String: Any] {
        guard let startTs = req["start_ts"] as? Double,
              let endTs = req["end_ts"] as? Double,
              endTs > startTs else {
            return ["ok": false, "error": "invalid start_ts/end_ts"]
        }
        let source = (req["source"] as? String ?? "mic").lowercased()
        let onlyActive = (req["only_active"] as? Bool) ?? false
        let audioPath = req["audio_path"] as? String

        if source == "mic" {
            scanNewRingAudio(forceFlushUpTo: endTs)
            if onlyActive {
                return ["ok": true]
            }

            var matched = overlappingMicEntries(startTs: startTs, endTs: endTs)

            // Backfill prefix if clip began before daemon's startup coverage window
            if startTs < initialCoverageStartTs - 0.5 {
                let prefixEnd = min(endTs, initialCoverageStartTs)
                let prefixCovered = matched.contains { $0.startTs <= startTs + 3.0 }
                if !prefixCovered && prefixEnd - startTs >= 0.25 {
                    let prefixSamples = readRingSamples(ringDir: config.ringDir, fromTs: startTs, toTs: prefixEnd)
                    if hasNonTrivialSignal(prefixSamples) {
                        let res = decodeSamplesWarm(prefixSamples)
                        if !res.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let ctx = sampleContextForTimestamp((startTs + prefixEnd) / 2.0)
                            let eval = evaluateContextRules(snapshot: ctx, config: loadAudioContextConfig())
                            appendTranscript(startTs: startTs, endTs: prefixEnd, result: res, context: ctx, tags: eval.tags)
                            matched = overlappingMicEntries(startTs: startTs, endTs: endTs)
                        }
                    }
                    initialCoverageStartTs = min(initialCoverageStartTs, startTs)
                }
            }

            // Fallback decode if no cached VAD segment overlapped (e.g. whisper, hold mode, or clip older than ring)
            if matched.isEmpty {
                var directSamples = readRingSamples(ringDir: config.ringDir, fromTs: startTs, toTs: endTs)
                let ringCoversEnough = hasNonTrivialSignal(directSamples)
                if !ringCoversEnough, let p = audioPath, !p.isEmpty {
                    directSamples = readSamplesFromAudioFile(path: p)
                }
                if !directSamples.isEmpty {
                    let res = decodeSamplesWarm(directSamples)
                    let text = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        // Only cache into live rolling log if within last 30 min
                        if endTs >= Date().timeIntervalSince1970 - 1800.0 {
                            let ctx = sampleContextForTimestamp((startTs + endTs) / 2.0)
                            let eval = evaluateContextRules(snapshot: ctx, config: loadAudioContextConfig())
                            appendTranscript(startTs: startTs, endTs: endTs, result: res, context: ctx, tags: eval.tags)
                        }
                        return [
                            "ok": true,
                            "text": text,
                            "lang": res.lang,
                            "event": res.event,
                            "source": "direct",
                        ]
                    }
                }
                return ["ok": true, "text": "", "event": ""]
            }

            let joined = matched.map { $0.text }.joined(separator: " ")
            let ev = matched.first(where: { !$0.event.isEmpty && $0.event != "Speech" })?.event ?? "Speech"
            return [
                "ok": true,
                "text": joined,
                "event": ev,
                "segments": matched.count,
            ]
        }

        // Non-mic sources ("system" or "mix"): warm decode without polluting mic transcripts.jsonl
        var tmpCfg = config
        tmpCfg.audioSource = AudioSource(rawValue: source) ?? .system
        let samples = readSourceSamples(config: tmpCfg, fromTs: startTs, toTs: endTs)
        guard !samples.isEmpty else {
            return ["ok": true, "text": "", "event": ""]
        }
        let res = decodeSamplesWarm(samples)
        return [
            "ok": true,
            "text": res.text.trimmingCharacters(in: .whitespacesAndNewlines),
            "lang": res.lang,
            "event": res.event,
        ]
    }

    private func acceptPendingClients() {
        while true {
            var addr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFd = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    accept(listenFd, saPtr, &len)
                }
            }
            if clientFd < 0 {
                break
            }
            handleClient(fd: clientFd)
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        // Make accepted client blocking with short timeout so a broken client cannot stall asrQueue
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
        setSocketTimeouts(fd: fd, seconds: 1.0)

        var reqData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while reqData.count < 65_536 {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            reqData.append(buf, count: n)
            if buf[0..<n].contains(UInt8(ascii: "\n")) { break }
        }
        if let nl = reqData.firstIndex(of: UInt8(ascii: "\n")) {
            reqData = reqData.prefix(nl)
        }

        let respObj: [String: Any]
        if let req = (try? JSONSerialization.jsonObject(with: reqData)) as? [String: Any],
           let op = req["op"] as? String {
            switch op {
            case "ping":
                respObj = [
                    "ok": true,
                    "pid": Int(getpid()),
                    "backend": runtime.backend.rawValue,
                    "version": sherpaVersion,
                    "segments": entries.count,
                ]
            case "flush_range":
                respObj = handleFlushRange(req: req)
            default:
                respObj = ["ok": false, "error": "unknown op: \(op)"]
            }
        } else {
            respObj = ["ok": false, "error": "invalid json request"]
        }

        guard var outData = try? JSONSerialization.data(withJSONObject: respObj, options: []) else { return }
        outData.append(UInt8(ascii: "\n"))
        var written = 0
        outData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while written < outData.count {
                let n = write(fd, base.advanced(by: written), outData.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }
}

var globalAsrDaemon: WarmAsrDaemon?
var globalSpawnedAsrProc: Process?

func runAsrDaemon(config: Config) {
    guard let runtime = resolveLocalSherpaRuntime(preferred: config.asrBackend, customModelDir: config.asrModelDir) else {
        fputs("❌ Local sherpa-onnx C library/model not found. Run scripts/install-asr.sh sensevoice\n", stderr)
        exit(1)
    }
    if let oldPid = readAsrDaemonPid(), oldPid != getpid() {
        kill(oldPid, SIGTERM)
        usleep(150_000)
    }
    writeAsrDaemonPid()

    let daemon = WarmAsrDaemon(config: config, runtime: runtime)
    do {
        try daemon.start()
    } catch {
        fputs("❌ Failed to start warm ASR daemon: \(error.localizedDescription)\n", stderr)
        try? FileManager.default.removeItem(atPath: kAsrDaemonPidPath)
        exit(1)
    }
    globalAsrDaemon = daemon
    CFRunLoopRun()
}

func spawnStandaloneAsrDaemonIfNeeded(config: Config) {
    guard !config.noSpawnAsr,
          isWarmAsrEnabledInConfig(),
          readAsrDaemonPid() == nil,
          resolveLocalSherpaRuntime() != nil else {
        return
    }
    let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
    guard FileManager.default.isExecutableFile(atPath: selfPath) else { return }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: selfPath)
    proc.arguments = [
        "--asr-daemon",
        "--ring-dir", config.ringDir,
        "--system-ring-dir", config.systemRingDir,
        "--inbox", config.inboxPath,
        "--transcripts", config.transcriptsPath,
    ]
    let logDir = FileManager.default.homeDirectoryForCurrentUser.path + "/.local/share/agy-sense/logs"
    try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
    let logPath = logDir + "/agy-asr.log"
    if !FileManager.default.fileExists(atPath: logPath) {
        FileManager.default.createFile(atPath: logPath, contents: Data())
    }
    if let fh = FileHandle(forWritingAtPath: logPath) {
        _ = try? fh.seekToEnd()
        proc.standardOutput = fh
        proc.standardError = fh
    }
    do {
        try proc.run()
        globalSpawnedAsrProc = proc
    } catch {
        fputs("⚠️  Could not auto-spawn warm ASR daemon: \(error.localizedDescription)\n", stderr)
    }
}

func runRingMode(config: Config) {
    ensureMicPermission()
    if let oldPid = readDaemonPid(), oldPid != getpid() {
        kill(oldPid, SIGTERM)
        usleep(150_000)
    }
    writeDaemonPid()
    spawnStandaloneAsrDaemonIfNeeded(config: config)
    let daemon = RingRecorderDaemon(config: config)
    do {
        try daemon.startEngine()
    } catch {
        fputs("❌ Failed to start ring audio engine: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
    globalRingDaemon = daemon

    guard installEventTap(for: config.hotkey) != nil else {
        fputs("❌ Cannot create CGEventTap (grant Input Monitoring / Accessibility permission).\n", stderr)
        exit(2)
    }
    if !config.keyExplicitlySet {
        installHotkeyReloadSignal()
    }

    print("🎧 agy-ptt (continuous ring buffer + tap-to-commit)")
    print("   Tap \(config.hotkey.label) (<0.4s):   Voice Enter — commit speech since last tap (auto-trimmed + 0.55s pre-roll)")
    print("   Hold \(config.hotkey.label) (≥0.4s):  Exact hold span (+ 0.55s pre-roll / 0.55s post-roll)")
    if config.ringForcePaste {
        print("   Delivery:   Always paste \"\(config.prefix)<path>\" into focused box (restores clipboard)")
    } else if config.smartPaste {
        print("   Delivery:   Smart — inbox.jsonl in terminal session; auto-paste \"\(config.prefix)<path>\" when no session owns focus")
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

    guard installEventTap(for: recorder.config.hotkey) != nil else {
        if recorder.config.mode == .once || recorder.config.mode == .daemon {
            fputs("❌ Cannot create CGEventTap (grant Input Monitoring / Accessibility permission).\n", stderr)
            exit(2)
        }
        print("⚠️  无法监听全局快捷键，切换为终端模式（按 Enter 录音/停止）：\n")
        runTUIMode(recorder: recorder)
        return
    }

    if recorder.config.mode == .once {
        fputs("Listening once (hold \(recorder.config.hotkey.label) to talk)...\n", stderr)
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
        print("   Trigger:    Hold \(recorder.config.hotkey.label) to talk, release to queue")
        print("   Clips:      \(recorder.config.outputDir)")
        print("   Inbox:      \(recorder.config.inboxPath)")
        print("   Ctrl+C to quit.\n")
        fflush(stdout)
        CFRunLoopRun()
        return
    }

    let axOK = AXIsProcessTrusted()
    print("🎧 agy-ptt (paste push-to-talk)")
    print("   Trigger:    Hold \(recorder.config.hotkey.label) to talk, release to stop")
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
    var stoppedAny = false
    if let pid = readDaemonPid() {
        kill(pid, SIGTERM)
        try? FileManager.default.removeItem(atPath: kDaemonPidPath)
        print("Stopped daemon (pid \(pid))")
        stoppedAny = true
    }
    if let asrPid = readAsrDaemonPid() {
        kill(asrPid, SIGTERM)
        try? FileManager.default.removeItem(atPath: kAsrDaemonPidPath)
        print("Stopped warm ASR daemon (pid \(asrPid))")
        stoppedAny = true
    }
    if !stoppedAny {
        print("No agy-ptt daemon running")
    }
case .status:
    let pidText = readDaemonPid().map { "running (pid \($0))" } ?? "stopped"
    let warmAsrText: String
    if let ping = queryWarmAsrSocket(payload: ["op": "ping"], timeoutSeconds: 0.4),
       (ping["ok"] as? Bool) == true {
        let apid = ping["pid"] as? Int ?? Int(readAsrDaemonPid() ?? 0)
        let backend = ping["backend"] as? String ?? "sherpa"
        let segs = ping["segments"] as? Int ?? 0
        warmAsrText = "running (pid \(apid), \(backend), \(segs) cached segments)"
    } else if let apid = readAsrDaemonPid() {
        warmAsrText = "starting (pid \(apid))"
    } else if resolveLocalSherpaRuntime() != nil {
        warmAsrText = "stopped (model installed)"
    } else {
        warmAsrText = "not installed (optional: scripts/install-asr.sh sensevoice)"
    }
    let owner = readCurrentOwner() ?? "(none)"
    let chunks = listRingChunks(ringDir: config.ringDir)
    let ringSec = chunks.reduce(0.0) { $0 + Double($1.sampleCount) / kSampleRate }
    let ringMB = Double(chunks.reduce(0) { $0 + $1.sampleCount * 2 }) / (1024.0 * 1024.0)
    let sysChunks = listRingChunks(ringDir: config.systemRingDir)
    let sysSec = sysChunks.reduce(0.0) { $0 + Double($1.sampleCount) / kSampleRate }
    let sysMB = Double(sysChunks.reduce(0) { $0 + $1.sampleCount * 2 }) / (1024.0 * 1024.0)
    let inboxCount = loadAllInboxEntries(inboxPath: config.inboxPath).count
    let ctxCfg = loadAudioContextConfig()
    print("Daemon:       \(pidText)")
    print("Warm ASR:     \(warmAsrText)")
    print("Context:      \(ctxCfg.rules.count) rules (\(ctxCfg.customRuleCount) custom, defaults \(ctxCfg.includeDefaults ? "on" : "off"), unmarked gap <= \(Int(ctxCfg.unmarkedMaxGapSeconds))s)")
    print("Hotkey:       \(config.hotkey.label)")
    print("Active owner: \(owner)")
    print(String(format: "Mic ring:     %.0fs (%.1f MB, %d chunks)", ringSec, ringMB, chunks.count))
    print(String(format: "System ring:  %.0fs (%.1f MB, %d chunks)", sysSec, sysMB, sysChunks.count))
    print("Inbox clips:  \(inboxCount)")
    print("Data dir:     \(config.baseDir)")
case .context:
    let collector = WindowContextCollector()
    collector.refreshFrontmostSyncOnMain()
    let snap = collector.captureSnapshot()
    let ctxCfg = loadAudioContextConfig()
    let eval = evaluateContextRules(snapshot: snap, config: ctxCfg)
    print("Frontmost:    \(snap.app.isEmpty ? "(unknown)" : snap.app) (\(snap.bundleId.isEmpty ? "-" : snap.bundleId))")
    print("Window:       \(snap.window.isEmpty ? "(none)" : snap.window)")
    if snap.overlays.isEmpty {
        print("Overlays:     (none)")
    } else {
        print("Overlays:     \(snap.overlays.count) active")
        for ov in snap.overlays {
            let winDesc = ov.window.isEmpty ? "" : " — \"\(ov.window)\""
            print("  • \(ov.app) (\(ov.bundleId.isEmpty ? "-" : ov.bundleId))\(winDesc)")
        }
    }
    let badgeText = eval.badges.isEmpty ? "(none)" : eval.badges.map { "[context:\($0)]" }.joined(separator: " ")
    print("Matched:      \(badgeText)")
    print("Unmarked act: \(eval.policy.rawValue)")
    print("Config:       \(agyConfigFilePath()) (\(ctxCfg.customRuleCount) custom + \(ctxCfg.rules.count - ctxCfg.customRuleCount) default rules; max gap \(Int(ctxCfg.unmarkedMaxGapSeconds))s, lookback \(Int(ctxCfg.unmarkedLookbackSeconds))s)")
case .asrDaemon:
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    runAsrDaemon(config: config)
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
