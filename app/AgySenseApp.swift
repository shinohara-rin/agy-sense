import AVFoundation
import AppKit
import ApplicationServices
import CoreGraphics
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

    private var lastMicOK = false
    private var lastScreenOK = false
    private var lastAxOK = false

    private var statusHeaderItem: NSMenuItem!
    private var audioStatsItem: NSMenuItem!
    private var screenStatsItem: NSMenuItem!
    private var ownerItem: NSMenuItem!
    private var permSeparatorItem: NSMenuItem!
    private var permMicItem: NSMenuItem!
    private var permScreenItem: NSMenuItem!
    private var permAxItem: NSMenuItem!
    private var revealAppItem: NSMenuItem!
    private var pauseScreenItem: NSMenuItem!
    private var invertGlowItem: NSMenuItem!
    private var toggleAudioItem: NSMenuItem!
    private var toggleScreenItem: NSMenuItem!
    private var refreshTimer: Timer?
    private var sigUsr1Source: DispatchSourceSignal?
    private let kInvertGlowKey = "glowOnActive"
    private let kInvertGlowPath = "/tmp/agy-screen-glow-on-active"

    private var macOSDir: String {
        Bundle.main.executableURL?.deletingLastPathComponent().path
            ?? (CommandLine.arguments[0] as NSString).deletingLastPathComponent
    }
    private var appBundleURL: URL {
        Bundle.main.bundleURL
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
        syncInvertGlowFlagFile()
        setupStatusBar()

        // Snapshot initial permission states
        lastMicOK = isMicGranted()
        lastScreenOK = CGPreflightScreenCaptureAccess()
        lastAxOK = AXIsProcessTrusted()

        // Never auto-pop permission prompts at launch; user clicks the ⚠️ menu items when ready.
        startAudioDaemon()
        startScreenDaemon()
        installChildSyncSignal()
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

    // MARK: - Permission Checks

    private func isMicGranted() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    private func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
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

        // Permissions section (live status lights + 1-click System Settings deep links)
        permSeparatorItem = NSMenuItem.separator()
        menu.addItem(permSeparatorItem)

        permMicItem = NSMenuItem(title: "Permissions: Microphone", action: #selector(onGrantMic), keyEquivalent: "")
        permMicItem.target = self
        menu.addItem(permMicItem)

        permScreenItem = NSMenuItem(title: "Permissions: Screen Recording", action: #selector(onGrantScreen), keyEquivalent: "")
        permScreenItem.target = self
        menu.addItem(permScreenItem)

        permAxItem = NSMenuItem(title: "Permissions: Accessibility", action: #selector(onGrantAx), keyEquivalent: "")
        permAxItem.target = self
        menu.addItem(permAxItem)

        revealAppItem = NSMenuItem(title: "Reveal AgySense.app in Finder (drag into Settings)", action: #selector(onRevealApp), keyEquivalent: "")
        revealAppItem.target = self
        menu.addItem(revealAppItem)

        menu.addItem(NSMenuItem.separator())

        pauseScreenItem = NSMenuItem(title: "Privacy Pause — Mic & Screen (F5)", action: #selector(onToggleScreenPause), keyEquivalent: "")
        pauseScreenItem.target = self
        menu.addItem(pauseScreenItem)

        invertGlowItem = NSMenuItem(title: "Edge Glow When Active (Invert)", action: #selector(onToggleInvertGlow), keyEquivalent: "")
        invertGlowItem.target = self
        menu.addItem(invertGlowItem)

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

    private func setStatusIcon(paused: Bool, active: Bool, needsPerms: Bool) {
        guard let btn = statusItem.button else { return }
        let symbolName: String
        if needsPerms {
            symbolName = "exclamationmark.circle.fill"
        } else if !active {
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
            btn.title = needsPerms ? "⚠" : (paused ? "⏸" : "◉")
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

    private func isPrivacyPaused() -> Bool {
        FileManager.default.fileExists(atPath: "/tmp/agy-screen-paused")
    }

    private func installChildSyncSignal() {
        signal(SIGUSR1, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        src.setEventHandler { [weak self] in
            self?.syncAudioWithPrivacyPause()
            self?.updateUI()
        }
        src.resume()
        sigUsr1Source = src
    }

    private func syncAudioWithPrivacyPause() {
        if isPrivacyPaused() {
            // Stop agy-ptt completely so macOS immediately releases the microphone & orange dot!
            if audioProc?.isRunning == true {
                stopAudioDaemon()
            }
        } else {
            if audioEnabled && isMicGranted() && AXIsProcessTrusted() && audioProc?.isRunning != true {
                startAudioDaemon()
            }
        }
    }

    private func startAudioDaemon() {
        guard audioEnabled, !isPrivacyPaused(), FileManager.default.isExecutableFile(atPath: pttBin) else { return }
        // Never spawn agy-ptt in a crash/prompt loop before permissions are actually granted!
        guard isMicGranted() && AXIsProcessTrusted() else { return }
        stopAudioDaemon()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pttBin)
        proc.arguments = ["--ring"]
        if let fh = openLogHandle("agy-ptt.log") {
            proc.standardOutput = fh
            proc.standardError = fh
        }
        proc.terminationHandler = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                guard let self, !self.isQuitting, self.audioEnabled, !self.isPrivacyPaused() else { return }
                guard self.isMicGranted() && AXIsProcessTrusted() else { return }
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
        // Never spawn agy-screen (which invokes SCShareableContent) before Screen Recording is granted!
        guard CGPreflightScreenCaptureAccess() else { return }
        stopScreenDaemon()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: screenBin)
        proc.arguments = ["--ring"]
        if let fh = openLogHandle("agy-screen.log") {
            proc.standardOutput = fh
            proc.standardError = fh
        }
        proc.terminationHandler = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                guard let self, !self.isQuitting, self.screenEnabled else { return }
                guard CGPreflightScreenCaptureAccess() else { return }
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

    // MARK: - Live Status Refresh & Auto-Heal on Permission Grant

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
        let micOK = isMicGranted()
        let screenOK = CGPreflightScreenCaptureAccess()
        let axOK = AXIsProcessTrusted()

        // Auto-start/stop child daemons in sync with permissions and F5 privacy pause
        let pausedNow = isPrivacyPaused()
        if audioEnabled && !pausedNow && micOK && axOK && audioProc?.isRunning != true {
            startAudioDaemon()
        } else if (pausedNow || !micOK || !axOK) && audioProc?.isRunning == true {
            stopAudioDaemon()
        }
        if screenEnabled && screenOK && screenProc?.isRunning != true {
            startScreenDaemon()
        } else if !screenOK && screenProc?.isRunning == true {
            stopScreenDaemon()
        }
        lastMicOK = micOK
        lastScreenOK = screenOK
        lastAxOK = axOK

        let allPermsOK = micOK && screenOK && axOK

        permMicItem.title = micOK ? "✅ Microphone" : "⚠️ Microphone — Click to Grant"
        permMicItem.isEnabled = !micOK

        permScreenItem.title = screenOK ? "✅ Screen Recording" : "⚠️ Screen Recording — Click to Grant"
        permScreenItem.isEnabled = !screenOK

        permAxItem.title = axOK ? "✅ Accessibility (Right ⌘ / F5 / AX)" : "⚠️ Accessibility — Click to Grant"
        permAxItem.isEnabled = !axOK

        // Keep menu ultra-clean once all permissions are granted (only show missing ones + reveal helper when needed)
        permSeparatorItem.isHidden = allPermsOK
        permMicItem.isHidden = allPermsOK
        permScreenItem.isHidden = allPermsOK
        permAxItem.isHidden = allPermsOK
        revealAppItem.isHidden = allPermsOK

        let audioAlive = audioProc?.isRunning == true
        let screenAlive = screenProc?.isRunning == true
        let screenPaused = FileManager.default.fileExists(atPath: "/tmp/agy-screen-paused")

        setStatusIcon(paused: screenPaused, active: audioAlive || screenAlive, needsPerms: !allPermsOK)

        if !allPermsOK {
            statusHeaderItem.title = "AgySense — Permissions Needed"
        } else if !audioAlive && !screenAlive {
            statusHeaderItem.title = "AgySense — Stopped"
        } else if screenPaused {
            statusHeaderItem.title = "AgySense — Privacy Pause (F5)"
        } else {
            statusHeaderItem.title = "AgySense — Listening & Watching"
        }

        let (aChunks, aMB) = dirStats(homeDir + "/Desktop/agy-ptt/ring", ext: ".pcm")
        let aState = !audioEnabled ? "OFF" : (screenPaused ? "PAUSED" : (audioAlive ? "ON" : "WAIT"))
        audioStatsItem.title = String(
            format: "  Audio:  %@ (%d chunks, %.1f MB)",
            aState, aChunks, aMB
        )

        let (sChunks, sMB) = dirStats(homeDir + "/Desktop/agy-screen/ring", ext: ".mp4")
        let sState = !screenAlive ? "OFF" : (screenPaused ? "PAUSED" : "ON")
        screenStatsItem.title = String(
            format: "  Screen: %@ (%d HEVC chunks, %.1f MB)",
            sState, sChunks, sMB
        )

        if let owner = try? String(contentsOfFile: "/tmp/agy-ptt-owner", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
            let short = owner.count > 12 ? String(owner.prefix(8)) + "…" : owner
            ownerItem.title = "  Focus:  session \(short)"
        } else {
            ownerItem.title = "  Focus:  (no active session — smart paste)"
        }

        pauseScreenItem.title = screenPaused ? "Resume Mic & Screen (F5)" : "Privacy Pause — Mic & Screen (F5)"
        pauseScreenItem.isEnabled = screenAlive
        invertGlowItem.state = UserDefaults.standard.bool(forKey: kInvertGlowKey) ? .on : .off
        toggleAudioItem.state = audioEnabled ? .on : .off
        toggleScreenItem.state = screenEnabled ? .on : .off
    }

    // MARK: - Permission Actions

    @objc private func onGrantMic() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                DispatchQueue.main.async { self?.updateUI() }
            }
        } else {
            openPrivacyPane("Privacy_Microphone")
        }
    }

    @objc private func onGrantScreen() {
        _ = CGRequestScreenCaptureAccess()
        openPrivacyPane("Privacy_ScreenCapture")
    }

    @objc private func onGrantAx() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        openPrivacyPane("Privacy_Accessibility")
    }

    @objc private func onRevealApp() {
        NSWorkspace.shared.activateFileViewerSelecting([appBundleURL])
    }

    // MARK: - Menu Actions

    private func syncInvertGlowFlagFile() {
        let onActive = UserDefaults.standard.bool(forKey: kInvertGlowKey)
        if onActive {
            try? "1\n".write(toFile: kInvertGlowPath, atomically: true, encoding: .utf8)
        } else {
            try? FileManager.default.removeItem(atPath: kInvertGlowPath)
        }
    }

    @objc private func onToggleInvertGlow() {
        let next = !UserDefaults.standard.bool(forKey: kInvertGlowKey)
        UserDefaults.standard.set(next, forKey: kInvertGlowKey)
        syncInvertGlowFlagFile()
        if let pid = screenProc?.processIdentifier, screenProc?.isRunning == true {
            kill(pid, SIGUSR2)
        }
        updateUI()
    }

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
