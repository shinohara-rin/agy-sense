import AppKit
import Foundation

// AgySense — Headless Menu-Bar Singleton Supervisor (LSUIElement = true)
// Owns one global agy-ptt (--ring) and one global agy-screen (--ring) child daemon
// inside the same .app bundle so macOS TCC permissions belong cleanly to AgySense.app.

final class AgySenseAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var audioProc: Process?
    private var screenProc: Process?
    private var audioEnabled = true
    private var screenEnabled = true
    private var isQuitting = false

    private var statusHeaderItem: NSMenuItem!
    private var audioStatsItem: NSMenuItem!
    private var screenStatsItem: NSMenuItem!
    private var ownerItem: NSMenuItem!
    private var pauseScreenItem: NSMenuItem!
    private var toggleAudioItem: NSMenuItem!
    private var toggleScreenItem: NSMenuItem!
    private var refreshTimer: Timer?

    private var macOSDir: String {
        Bundle.main.executableURL?.deletingLastPathComponent().path
            ?? (CommandLine.arguments[0] as NSString).deletingLastPathComponent
    }
    private var pttBin: String { (macOSDir as NSString).appendingPathComponent("agy-ptt") }
    private var screenBin: String { (macOSDir as NSString).appendingPathComponent("agy-screen") }
    private var homeDir: String { FileManager.default.homeDirectoryForCurrentUser.path }
    private var logsDir: String { homeDir + "/.local/share/agy-sense/logs" }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Enforce single instance across the whole Mac
        if let bid = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                .filter { $0.processIdentifier != getpid() }
            if !others.isEmpty {
                fputs("AgySense is already running (pid \(others[0].processIdentifier)).\n", stderr)
                NSApp.terminate(nil)
                return
            }
        }

        try? FileManager.default.createDirectory(atPath: logsDir, withIntermediateDirectories: true)
        setupStatusBar()
        startAudioDaemon()
        startScreenDaemon()
        updateUI()

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.updateUI()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        isQuitting = true
        stopAudioDaemon()
        stopScreenDaemon()
    }

    // MARK: - Menu Bar UI (No Windows, Status Item Only)

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()

        statusHeaderItem = NSMenuItem(title: "AgySense — Starting…", action: nil, keyEquivalent: "")
        statusHeaderItem.isEnabled = false
        menu.addItem(statusHeaderItem)

        audioStatsItem = NSMenuItem(title: "  Audio:  initializing…", action: nil, keyEquivalent: "")
        audioStatsItem.isEnabled = false
        menu.addItem(audioStatsItem)

        screenStatsItem = NSMenuItem(title: "  Screen: initializing…", action: nil, keyEquivalent: "")
        screenStatsItem.isEnabled = false
        menu.addItem(screenStatsItem)

        ownerItem = NSMenuItem(title: "  Focus:  (none)", action: nil, keyEquivalent: "")
        ownerItem.isEnabled = false
        menu.addItem(ownerItem)

        menu.addItem(NSMenuItem.separator())

        pauseScreenItem = NSMenuItem(title: "Pause Screen Capture (F5)", action: #selector(onToggleScreenPause), keyEquivalent: "")
        pauseScreenItem.target = self
        menu.addItem(pauseScreenItem)

        toggleAudioItem = NSMenuItem(title: "Audio Ring (Right ⌘)", action: #selector(onToggleAudio), keyEquivalent: "")
        toggleAudioItem.target = self
        menu.addItem(toggleAudioItem)

        toggleScreenItem = NSMenuItem(title: "Screen + AX Ring (F5)", action: #selector(onToggleScreen), keyEquivalent: "")
        toggleScreenItem.target = self
        menu.addItem(toggleScreenItem)

        menu.addItem(NSMenuItem.separator())

        let openLog = NSMenuItem(title: "Open Activity Log", action: #selector(onOpenActivityLog), keyEquivalent: "")
        openLog.target = self
        menu.addItem(openLog)

        let openClips = NSMenuItem(title: "Open Clips Folder", action: #selector(onOpenClipsFolder), keyEquivalent: "")
        openClips.target = self
        menu.addItem(openClips)

        let restart = NSMenuItem(title: "Restart Daemons", action: #selector(onRestartDaemons), keyEquivalent: "r")
        restart.target = self
        menu.addItem(restart)

        menu.addItem(NSMenuItem.separator())

        let quit = NSMenuItem(title: "Quit AgySense", action: #selector(onQuit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
    }

    private func setStatusIcon(paused: Bool, active: Bool) {
        guard let btn = statusItem.button else { return }
        let symbolName: String
        if !active {
            symbolName = "waveform.circle"
        } else if paused {
            symbolName = "eye.slash.circle.fill"
        } else {
            symbolName = "waveform.circle.fill"
        }
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "AgySense") {
            img.isTemplate = true
            btn.image = img
            btn.title = ""
        } else {
            btn.title = paused ? "⏸" : "◉"
        }
    }

    // MARK: - Child Daemon Supervision

    private func openLogHandle(_ name: String) -> FileHandle? {
        let path = (logsDir as NSString).appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: Data())
        }
        let fh = FileHandle(forWritingAtPath: path)
        _ = try? fh?.seekToEnd()
        return fh
    }

    private func startAudioDaemon() {
        guard audioEnabled, FileManager.default.isExecutableFile(atPath: pttBin) else { return }
        stopAudioDaemon()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pttBin)
        proc.arguments = ["--ring"]
        if let fh = openLogHandle("agy-ptt.log") {
            proc.standardOutput = fh
            proc.standardError = fh
        }
        proc.terminationHandler = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard let self, !self.isQuitting, self.audioEnabled else { return }
                if self.audioProc?.isRunning != true {
                    self.startAudioDaemon()
                }
            }
        }
        do {
            try proc.run()
            audioProc = proc
        } catch {
            fputs("Failed to launch agy-ptt: \(error)\n", stderr)
        }
    }

    private func stopAudioDaemon() {
        if let p = audioProc, p.isRunning {
            p.terminate()
        }
        audioProc = nil
    }

    private func startScreenDaemon() {
        guard screenEnabled, FileManager.default.isExecutableFile(atPath: screenBin) else { return }
        stopScreenDaemon()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: screenBin)
        proc.arguments = ["--ring"]
        if let fh = openLogHandle("agy-screen.log") {
            proc.standardOutput = fh
            proc.standardError = fh
        }
        proc.terminationHandler = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard let self, !self.isQuitting, self.screenEnabled else { return }
                if self.screenProc?.isRunning != true {
                    self.startScreenDaemon()
                }
            }
        }
        do {
            try proc.run()
            screenProc = proc
        } catch {
            fputs("Failed to launch agy-screen: \(error)\n", stderr)
        }
    }

    private func stopScreenDaemon() {
        if let p = screenProc, p.isRunning {
            p.terminate()
        }
        screenProc = nil
    }

    // MARK: - Live Status Refresh

    private func dirStats(_ path: String, ext: String) -> (Int, Double) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: path) else { return (0, 0) }
        var count = 0
        var bytes: UInt64 = 0
        for f in files where f.hasSuffix(ext) {
            count += 1
            let full = (path as NSString).appendingPathComponent(f)
            if let sz = (try? fm.attributesOfItem(atPath: full))?[.size] as? UInt64 {
                bytes += sz
            }
        }
        return (count, Double(bytes) / (1024.0 * 1024.0))
    }

    private func updateUI() {
        let audioAlive = audioProc?.isRunning == true
        let screenAlive = screenProc?.isRunning == true
        let screenPaused = FileManager.default.fileExists(atPath: "/tmp/agy-screen-paused")

        setStatusIcon(paused: screenPaused, active: audioAlive || screenAlive)

        if !audioAlive && !screenAlive {
            statusHeaderItem.title = "AgySense — Stopped"
        } else if screenPaused {
            statusHeaderItem.title = "AgySense — Privacy Pause (F5)"
        } else {
            statusHeaderItem.title = "AgySense — Listening & Watching"
        }

        let (aChunks, aMB) = dirStats(homeDir + "/Desktop/agy-ptt/ring", ext: ".pcm")
        audioStatsItem.title = String(
            format: "  Audio:  %@ (%d chunks, %.1f MB)",
            audioAlive ? "ON" : "OFF", aChunks, aMB
        )

        let (sFrames, sMB) = dirStats(homeDir + "/Desktop/agy-screen/ring", ext: ".jpg")
        let sState = !screenAlive ? "OFF" : (screenPaused ? "PAUSED" : "ON")
        screenStatsItem.title = String(
            format: "  Screen: %@ (%d frames, %.1f MB)",
            sState, sFrames, sMB
        )

        if let owner = try? String(contentsOfFile: "/tmp/agy-ptt-owner", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
            let short = owner.count > 12 ? String(owner.prefix(8)) + "…" : owner
            ownerItem.title = "  Focus:  session \(short)"
        } else {
            ownerItem.title = "  Focus:  (no active session — smart paste)"
        }

        pauseScreenItem.title = screenPaused ? "Resume Screen Capture (F5)" : "Pause Screen Capture (F5)"
        pauseScreenItem.isEnabled = screenAlive
        toggleAudioItem.state = audioEnabled ? .on : .off
        toggleScreenItem.state = screenEnabled ? .on : .off
    }

    // MARK: - Menu Actions

    @objc private func onToggleScreenPause() {
        if let pid = screenProc?.processIdentifier, screenProc?.isRunning == true {
            kill(pid, SIGUSR1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.updateUI()
            }
        }
    }

    @objc private func onToggleAudio() {
        audioEnabled.toggle()
        if audioEnabled { startAudioDaemon() } else { stopAudioDaemon() }
        updateUI()
    }

    @objc private func onToggleScreen() {
        screenEnabled.toggle()
        if screenEnabled { startScreenDaemon() } else { stopScreenDaemon() }
        updateUI()
    }

    @objc private func onOpenActivityLog() {
        let p = homeDir + "/Desktop/agy-screen/activity.log"
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
    }

    @objc private func onOpenClipsFolder() {
        let p = homeDir + "/Desktop/agy-ptt/clips"
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
    }

    @objc private func onRestartDaemons() {
        if audioEnabled { startAudioDaemon() }
        if screenEnabled { startScreenDaemon() }
        updateUI()
    }

    @objc private func onQuit() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AgySenseAppDelegate()
app.delegate = delegate
app.run()
