import AVFoundation
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ServiceManagement

// AgySense — Headless Menu-Bar Singleton Supervisor (LSUIElement = true)
// Owns one global agy-ptt (--ring) and one global agy-screen (--ring) child daemon
// inside the same .app bundle so macOS TCC permissions belong cleanly to AgySense.app.

// MARK: - Shared Paths & Hotkey Config

func defaultSenseRootDir() -> String {
    if let env = ProcessInfo.processInfo.environment["AGY_SENSE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !env.isEmpty {
        return (env as NSString).expandingTildeInPath
    }
    return FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Application Support/AgySense"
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

func modifierKeyLabel(for keyCode: Int64) -> String? {
    switch keyCode {
    case 54: return "Right ⌘"
    case 55: return "Left ⌘"
    case 61: return "Right ⌥"
    case 58: return "Left ⌥"
    case 62: return "Right ⌃"
    case 59: return "Left ⌃"
    case 60: return "Right ⇧"
    case 56: return "Left ⇧"
    case 63: return "Fn"
    default: return nil
    }
}

func regularKeyName(for keyCode: Int64) -> String {
    switch keyCode {
    case 0: return "A"
    case 1: return "S"
    case 2: return "D"
    case 3: return "F"
    case 4: return "H"
    case 5: return "G"
    case 6: return "Z"
    case 7: return "X"
    case 8: return "C"
    case 9: return "V"
    case 11: return "B"
    case 12: return "Q"
    case 13: return "W"
    case 14: return "E"
    case 15: return "R"
    case 16: return "Y"
    case 17: return "T"
    case 18: return "1"
    case 19: return "2"
    case 20: return "3"
    case 21: return "4"
    case 22: return "6"
    case 23: return "5"
    case 24: return "="
    case 25: return "9"
    case 26: return "7"
    case 27: return "-"
    case 28: return "8"
    case 29: return "0"
    case 30: return "]"
    case 31: return "O"
    case 32: return "U"
    case 33: return "["
    case 34: return "I"
    case 35: return "P"
    case 36: return "Return"
    case 37: return "L"
    case 38: return "J"
    case 39: return "'"
    case 40: return "K"
    case 41: return ";"
    case 42: return "\\"
    case 43: return ","
    case 44: return "/"
    case 45: return "N"
    case 46: return "M"
    case 47: return "."
    case 48: return "Tab"
    case 49: return "Space"
    case 50: return "`"
    case 51: return "Delete"
    case 53: return "Esc"
    case 64: return "F17"
    case 76: return "Enter"
    case 79: return "F18"
    case 80: return "F19"
    case 90: return "F20"
    case 96: return "F5"
    case 97: return "F6"
    case 98: return "F7"
    case 99: return "F3"
    case 100: return "F8"
    case 101: return "F9"
    case 103: return "F11"
    case 105: return "F13"
    case 106: return "F16"
    case 107: return "F14"
    case 109: return "F10"
    case 111: return "F12"
    case 113: return "F15"
    case 115: return "Home"
    case 116: return "PgUp"
    case 117: return "FwdDel"
    case 118: return "F4"
    case 119: return "End"
    case 120: return "F2"
    case 121: return "PgDn"
    case 122: return "F1"
    case 123: return "←"
    case 124: return "→"
    case 125: return "↓"
    case 126: return "↑"
    default: return "Key \(keyCode)"
    }
}

func formatHotkeyLabel(keyCode: Int64, modifiers: CGEventFlags, isModifierOnly: Bool) -> String {
    if isModifierOnly {
        return modifierKeyLabel(for: keyCode) ?? "Key \(keyCode)"
    }
    var prefix = ""
    if modifiers.contains(.maskControl) { prefix += "⌃" }
    if modifiers.contains(.maskAlternate) { prefix += "⌥" }
    if modifiers.contains(.maskShift) { prefix += "⇧" }
    if modifiers.contains(.maskCommand) { prefix += "⌘" }
    let keyName = regularKeyName(for: keyCode)
    if prefix.isEmpty { return keyName }
    return keyName.count == 1 ? "\(prefix)\(keyName)" : "\(prefix) \(keyName)"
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
}

func agyConfigFilePath() -> String {
    FileManager.default.homeDirectoryForCurrentUser.path + "/.config/agy-sense/config.json"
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
    let finalLabel = (label?.isEmpty == false)
        ? label!
        : formatHotkeyLabel(keyCode: keyCode, modifiers: CGEventFlags(rawValue: mods), isModifierOnly: isModOnly)
    let normMods = isModOnly ? 0 : CGEventFlags(rawValue: mods).intersection(kNormalizedModifierMask).rawValue
    return CustomHotkey(keyCode: keyCode, modifiers: normMods, isModifierOnly: isModOnly, label: finalLabel)
}

func saveHotkeyConfig(_ hotkey: CustomHotkey) {
    let path = agyConfigFilePath()
    let dir = (path as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

    var root: [String: Any] = [:]
    if let existingData = try? Data(contentsOf: URL(fileURLWithPath: path)),
       let existingObj = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
        root = existingObj
    }
    root["hotkey"] = [
        "key_code": hotkey.keyCode,
        "modifiers": hotkey.modifiers,
        "is_modifier_only": hotkey.isModifierOnly,
        "label": hotkey.label,
    ]
    if let outData = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
        try? outData.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

// MARK: - Floating Click-to-Record Hotkey HUD Pill

private func hotkeyRecorderTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let recorder = Unmanaged<HotkeyRecorderHUD>.fromOpaque(refcon).takeUnretainedValue()
    return recorder.handleTapEvent(type: type, event: event)
}

final class HotkeyRecorderHUD {
    private var panel: NSPanel?
    private var labelField: NSTextField?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var timeoutWork: DispatchWorkItem?
    private var pendingModifierKeyCode: Int64?
    private var multiModifierUsed = false
    private var finished = false

    private let onComplete: (CustomHotkey?) -> Void

    init(onComplete: @escaping (CustomHotkey?) -> Void) {
        self.onComplete = onComplete
    }

    func start() {
        showHUD(text: "Press new Voice Hotkey… (modifier or combo · Esc to cancel)")

        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
            | CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.keyUp.rawValue)

        let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: hotkeyRecorderTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )

        guard let tap else {
            updateHUDText("Grant Accessibility permission first", accent: NSColor.systemOrange)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                self?.dismissAndNotify(nil)
            }
            return
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        let timeout = DispatchWorkItem { [weak self] in
            self?.cancel()
        }
        timeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 15.0, execute: timeout)
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        tearDownTap()
        dismissAndNotify(nil)
    }

    fileprivate func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard !finished else { return Unmanaged.passUnretained(event) }

        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if isRepeat { return nil }
            let mods = event.flags.intersection(kNormalizedModifierMask)

            // Esc (without modifiers) cancels recording cleanly
            if keyCode == 53 && mods.isEmpty {
                DispatchQueue.main.async { [weak self] in self?.cancel() }
                return nil
            }

            let label = formatHotkeyLabel(keyCode: keyCode, modifiers: mods, isModifierOnly: false)
            let hk = CustomHotkey(
                keyCode: keyCode,
                modifiers: mods.rawValue,
                isModifierOnly: false,
                label: label
            )
            finished = true
            tearDownTap()
            DispatchQueue.main.async { [weak self] in self?.finishWithSaved(hk) }
            return nil
        }

        if type == .keyUp {
            return nil
        }

        if type == .flagsChanged {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            guard let flagMask = modifierFlagMask(for: keyCode) else {
                return Unmanaged.passUnretained(event)
            }
            let pressed = event.flags.contains(flagMask)
            let activeNormMods = event.flags.intersection(kNormalizedModifierMask)

            if pressed {
                if pendingModifierKeyCode == nil {
                    let others = activeNormMods.subtracting(flagMask)
                    if others.isEmpty {
                        pendingModifierKeyCode = keyCode
                        multiModifierUsed = false
                    } else {
                        multiModifierUsed = true
                    }
                } else if pendingModifierKeyCode != keyCode {
                    multiModifierUsed = true
                    pendingModifierKeyCode = nil
                }
            } else {
                if pendingModifierKeyCode == keyCode && !multiModifierUsed {
                    let label = formatHotkeyLabel(keyCode: keyCode, modifiers: [], isModifierOnly: true)
                    let hk = CustomHotkey(
                        keyCode: keyCode,
                        modifiers: 0,
                        isModifierOnly: true,
                        label: label
                    )
                    finished = true
                    tearDownTap()
                    DispatchQueue.main.async { [weak self] in self?.finishWithSaved(hk) }
                    return Unmanaged.passUnretained(event)
                }
                if activeNormMods.isEmpty && !event.flags.contains(.maskSecondaryFn) {
                    pendingModifierKeyCode = nil
                    multiModifierUsed = false
                }
            }
            return Unmanaged.passUnretained(event)
        }

        return Unmanaged.passUnretained(event)
    }

    private func tearDownTap() {
        timeoutWork?.cancel()
        timeoutWork = nil
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            runLoopSource = nil
        }
    }

    private func finishWithSaved(_ hotkey: CustomHotkey) {
        updateHUDText("Saved: \(hotkey.label)", accent: NSColor(calibratedRed: 0.35, green: 0.88, blue: 0.98, alpha: 1.0))
        onComplete(hotkey)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.fadeOutPanel()
        }
    }

    private func dismissAndNotify(_ hotkey: CustomHotkey?) {
        onComplete(hotkey)
        fadeOutPanel()
    }

    private func showHUD(text: String) {
        let width: CGFloat = 460
        let height: CGFloat = 44
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let rect = NSRect(
            x: visible.midX - width / 2.0,
            y: visible.maxY - height - 22.0,
            width: width,
            height: height
        )

        let p = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.appearance = NSAppearance(named: .darkAqua)
        p.alphaValue = 0.0

        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: rect.size))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = height / 2.0
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1.0
        effect.layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.16).cgColor

        let tf = NSTextField(labelWithString: text)
        tf.font = NSFont.systemFont(ofSize: 13.5, weight: .medium)
        tf.textColor = NSColor.white.withAlphaComponent(0.95)
        tf.alignment = .center
        tf.lineBreakMode = .byTruncatingTail
        tf.frame = NSRect(x: 18, y: (height - 20) / 2.0, width: width - 36, height: 20)
        effect.addSubview(tf)

        p.contentView = effect
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            p.animator().alphaValue = 1.0
        }

        panel = p
        labelField = tf
    }

    private func updateHUDText(_ text: String, accent: NSColor? = nil) {
        labelField?.stringValue = text
        if let accent {
            labelField?.textColor = accent
        }
    }

    private func fadeOutPanel() {
        guard let p = panel else { return }
        panel = nil
        labelField = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            p.animator().alphaValue = 0.0
        }, completionHandler: {
            p.orderOut(nil)
        })
    }
}

// MARK: - Menu-Bar Supervisor Delegate

final class AgySenseAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var audioProc: Process?
    private var asrProc: Process?
    private var screenProc: Process?
    private var audioEnabled = true
    private var screenEnabled = true
    private var isQuitting = false

    private var lastMicOK = false
    private var lastScreenOK = false
    private var lastAxOK = false
    private var currentHotkey: CustomHotkey = .defaultRightCommand
    private var hotkeyRecorder: HotkeyRecorderHUD?

    private var statusHeaderItem: NSMenuItem!
    private var audioStatsItem: NSMenuItem!
    private var sysAudioStatsItem: NSMenuItem!
    private var asrStatsItem: NSMenuItem!
    private var screenStatsItem: NSMenuItem!
    private var ownerItem: NSMenuItem!
    private var permSeparatorItem: NSMenuItem!
    private var permMicItem: NSMenuItem!
    private var permScreenItem: NSMenuItem!
    private var permAxItem: NSMenuItem!
    private var revealAppItem: NSMenuItem!
    private var relaunchItem: NSMenuItem!
    private var pauseScreenItem: NSMenuItem!
    private var invertGlowItem: NSMenuItem!
    private var voiceHotkeyItem: NSMenuItem!
    private var launchAtLoginItem: NSMenuItem!
    private var toggleAudioItem: NSMenuItem!
    private var toggleSysAudioItem: NSMenuItem!
    private var toggleAsrItem: NSMenuItem!
    private var toggleScreenItem: NSMenuItem!
    private var refreshTimer: Timer?
    private var sigUsr1Source: DispatchSourceSignal?
    private let kInvertGlowKey = "glowOnPaused"
    private let kInvertGlowPath = "/tmp/agy-screen-glow-on-paused"
    private let kSystemAudioEnabledKey = "systemAudioEnabled"
    private let kSystemAudioOffPath = "/tmp/agy-system-audio-off"
    private let kWarmAsrEnabledKey = "warmAsrEnabled"

    private var warmAsrEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: kWarmAsrEnabledKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: kWarmAsrEnabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: kWarmAsrEnabledKey)
        }
    }

    private var systemAudioEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: kSystemAudioEnabledKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: kSystemAudioEnabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: kSystemAudioEnabledKey)
        }
    }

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
    private var senseRootDir: String { defaultSenseRootDir() }
    private var audioDataDir: String { senseRootDir + "/audio" }
    private var screenDataDir: String { senseRootDir + "/screen" }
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
        currentHotkey = loadHotkeyConfig()
        syncInvertGlowFlagFile()
        syncSystemAudioFlagFile()
        setupStatusBar()

        // Snapshot initial permission states
        lastMicOK = isMicGranted()
        lastScreenOK = CGPreflightScreenCaptureAccess()
        lastAxOK = AXIsProcessTrusted()

        // Never auto-pop permission prompts at launch; user clicks the ⚠️ menu items when ready.
        startAudioDaemon()
        startAsrDaemon()
        startScreenDaemon()
        installChildSyncSignal()
        updateUI()

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.updateUI()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        isQuitting = true
        hotkeyRecorder?.cancel()
        stopAudioDaemon()
        stopAsrDaemon()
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

        audioStatsItem = NSMenuItem(title: "  Audio:    initializing…", action: nil, keyEquivalent: "")
        audioStatsItem.isEnabled = false
        menu.addItem(audioStatsItem)

        sysAudioStatsItem = NSMenuItem(title: "  SysAudio: initializing…", action: nil, keyEquivalent: "")
        sysAudioStatsItem.isEnabled = false
        menu.addItem(sysAudioStatsItem)

        asrStatsItem = NSMenuItem(title: "  ASR:      initializing…", action: nil, keyEquivalent: "")
        asrStatsItem.isEnabled = false
        menu.addItem(asrStatsItem)

        screenStatsItem = NSMenuItem(title: "  Screen:   initializing…", action: nil, keyEquivalent: "")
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

        relaunchItem = NSMenuItem(title: "Relaunch AgySense (apply granted permissions)", action: #selector(onRelaunchApp), keyEquivalent: "")
        relaunchItem.target = self
        menu.addItem(relaunchItem)

        menu.addItem(NSMenuItem.separator())

        pauseScreenItem = NSMenuItem(title: "Privacy Pause — Mic & Screen (F5)", action: #selector(onToggleScreenPause), keyEquivalent: "")
        pauseScreenItem.target = self
        menu.addItem(pauseScreenItem)

        invertGlowItem = NSMenuItem(title: "Edge Glow When Paused (Invert)", action: #selector(onToggleInvertGlow), keyEquivalent: "")
        invertGlowItem.target = self
        menu.addItem(invertGlowItem)

        voiceHotkeyItem = NSMenuItem(title: "Voice Hotkey: \(currentHotkey.label)", action: #selector(onRecordVoiceHotkey), keyEquivalent: "")
        voiceHotkeyItem.target = self
        menu.addItem(voiceHotkeyItem)

        launchAtLoginItem = NSMenuItem(title: "Launch at Login", action: #selector(onToggleLaunchAtLogin), keyEquivalent: "")
        launchAtLoginItem.target = self
        menu.addItem(launchAtLoginItem)

        menu.addItem(NSMenuItem.separator())

        toggleAudioItem = NSMenuItem(title: "Audio Ring (\(currentHotkey.label))", action: #selector(onToggleAudio), keyEquivalent: "")
        toggleAudioItem.target = self
        menu.addItem(toggleAudioItem)

        toggleSysAudioItem = NSMenuItem(title: "System Audio Ring", action: #selector(onToggleSysAudio), keyEquivalent: "")
        toggleSysAudioItem.target = self
        menu.addItem(toggleSysAudioItem)

        toggleAsrItem = NSMenuItem(title: "Background Warm ASR", action: #selector(onToggleAsr), keyEquivalent: "")
        toggleAsrItem.target = self
        menu.addItem(toggleAsrItem)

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
        proc.arguments = ["--ring", "--no-spawn-asr"]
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

    private func hasLocalSherpaModel() -> Bool {
        let fm = FileManager.default
        let libCandidates = [
            homeDir + "/.local/share/agy-sense/sherpa-onnx/lib",
            "/opt/homebrew/lib",
            "/usr/local/lib",
        ]
        let hasLib = libCandidates.contains { dir in
            fm.fileExists(atPath: dir + "/libsherpa-onnx-c-api.dylib") &&
                fm.fileExists(atPath: dir + "/libonnxruntime.dylib")
        }
        guard hasLib else { return false }
        let sense = homeDir + "/.local/share/agy-sense/models/sense-voice-int8/model.int8.onnx"
        let para = homeDir + "/.local/share/agy-sense/models/paraformer-zh-small/model.int8.onnx"
        return fm.fileExists(atPath: sense) || fm.fileExists(atPath: para)
    }

    private func countTranscriptSegments() -> Int {
        let path = audioDataDir + "/transcripts.jsonl"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n", omittingEmptySubsequences: true).count
    }

    private func startAsrDaemon() {
        guard audioEnabled, warmAsrEnabled, hasLocalSherpaModel(),
              FileManager.default.isExecutableFile(atPath: pttBin) else { return }
        stopAsrDaemon()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pttBin)
        proc.arguments = ["--asr-daemon"]
        if let fh = openLogHandle("agy-asr.log") {
            proc.standardOutput = fh
            proc.standardError = fh
        }
        proc.terminationHandler = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                guard let self, !self.isQuitting, self.audioEnabled, self.warmAsrEnabled, self.hasLocalSherpaModel() else { return }
                if self.asrProc?.isRunning != true {
                    self.startAsrDaemon()
                }
            }
        }
        do {
            try proc.run()
            asrProc = proc
        } catch {
            fputs("Failed to launch agy-ptt --asr-daemon: \(error)\n", stderr)
        }
    }

    private func stopAsrDaemon() {
        if let p = asrProc, p.isRunning {
            p.terminate()
        }
        asrProc = nil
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
        let hasAsrModel = hasLocalSherpaModel()
        if audioEnabled && warmAsrEnabled && hasAsrModel && asrProc?.isRunning != true {
            startAsrDaemon()
        } else if (!audioEnabled || !warmAsrEnabled || !hasAsrModel) && asrProc?.isRunning == true {
            stopAsrDaemon()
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

        permAxItem.title = axOK ? "✅ Accessibility (\(currentHotkey.label) / F5 / AX)" : "⚠️ Accessibility — Click to Grant"
        permAxItem.isEnabled = !axOK

        // Keep menu ultra-clean once all permissions are granted (only show missing ones + helpers when needed)
        permSeparatorItem.isHidden = allPermsOK
        permMicItem.isHidden = allPermsOK
        permScreenItem.isHidden = allPermsOK
        permAxItem.isHidden = allPermsOK
        revealAppItem.isHidden = allPermsOK
        relaunchItem.isHidden = allPermsOK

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

        let (aChunks, aMB) = dirStats(audioDataDir + "/ring", ext: ".pcm")
        let aState = !audioEnabled ? "OFF" : (screenPaused ? "PAUSED" : (audioAlive ? "ON" : "WAIT"))
        audioStatsItem.title = String(
            format: "  Audio:    %@ (%d chunks, %.1f MB)",
            aState, aChunks, aMB
        )

        let (saChunks, saMB) = dirStats(audioDataDir + "/system-ring", ext: ".pcm")
        let saOn = systemAudioEnabled && screenEnabled
        let saState = !saOn ? "OFF" : (screenPaused ? "PAUSED" : (screenAlive ? "ON" : "WAIT"))
        sysAudioStatsItem.title = String(
            format: "  SysAudio: %@ (%d chunks, %.1f MB)",
            saState, saChunks, saMB
        )

        let asrAlive = asrProc?.isRunning == true
        if !hasAsrModel {
            asrStatsItem.title = "  ASR:      not installed (optional)"
        } else if !audioEnabled || !warmAsrEnabled {
            asrStatsItem.title = "  ASR:      OFF"
        } else if screenPaused {
            asrStatsItem.title = asrAlive ? "  ASR:      PAUSED (warm)" : "  ASR:      PAUSED"
        } else if asrAlive {
            let segs = countTranscriptSegments()
            asrStatsItem.title = "  ASR:      ON (warm, \(segs) segs)"
        } else {
            asrStatsItem.title = "  ASR:      WAIT"
        }

        let (sChunks, sMB) = dirStats(screenDataDir + "/ring", ext: ".mp4")
        let sState = !screenAlive ? "OFF" : (screenPaused ? "PAUSED" : "ON")
        screenStatsItem.title = String(
            format: "  Screen:   %@ (%d HEVC chunks, %.1f MB)",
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
        voiceHotkeyItem.title = "Voice Hotkey: \(currentHotkey.label)"
        launchAtLoginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        toggleAudioItem.title = "Audio Ring (\(currentHotkey.label))"
        toggleAudioItem.state = audioEnabled ? .on : .off
        toggleSysAudioItem.state = systemAudioEnabled ? .on : .off
        toggleAsrItem.isEnabled = hasAsrModel
        toggleAsrItem.state = (warmAsrEnabled && hasAsrModel) ? .on : .off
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

    @objc private func onRelaunchApp() {
        let bundlePath = appBundleURL.path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "sleep 0.6 && /usr/bin/open -n \"$1\"", "_", bundlePath]
        do {
            try proc.run()
        } catch {
            fputs("Failed to schedule relaunch: \(error.localizedDescription)\n", stderr)
            return
        }
        NSApp.terminate(nil)
    }

    // MARK: - Menu Actions

    private func syncInvertGlowFlagFile() {
        let onPaused = UserDefaults.standard.bool(forKey: kInvertGlowKey)
        if onPaused {
            try? "1\n".write(toFile: kInvertGlowPath, atomically: true, encoding: .utf8)
        } else {
            try? FileManager.default.removeItem(atPath: kInvertGlowPath)
        }
    }

    private func syncSystemAudioFlagFile() {
        if systemAudioEnabled {
            try? FileManager.default.removeItem(atPath: kSystemAudioOffPath)
        } else {
            try? "1\n".write(toFile: kSystemAudioOffPath, atomically: true, encoding: .utf8)
        }
    }

    @objc private func onToggleSysAudio() {
        systemAudioEnabled.toggle()
        syncSystemAudioFlagFile()
        if let pid = screenProc?.processIdentifier, screenProc?.isRunning == true {
            kill(pid, SIGUSR2)
        }
        updateUI()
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

    @objc private func onRecordVoiceHotkey() {
        hotkeyRecorder?.cancel()
        weak var recorderRef: HotkeyRecorderHUD?
        let recorder = HotkeyRecorderHUD { [weak self] captured in
            guard let self else { return }
            if let hk = captured {
                self.currentHotkey = hk
                saveHotkeyConfig(hk)
                self.notifyAudioDaemonHotkeyChanged()
                self.updateUI()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
                if let ref = recorderRef, self?.hotkeyRecorder === ref {
                    self?.hotkeyRecorder = nil
                }
            }
        }
        recorderRef = recorder
        hotkeyRecorder = recorder
        recorder.start()
    }

    private func notifyAudioDaemonHotkeyChanged() {
        if let pid = audioProc?.processIdentifier, audioProc?.isRunning == true {
            kill(pid, SIGUSR1)
            return
        }
        if let s = try? String(contentsOfFile: "/tmp/agy-ptt-daemon.pid", encoding: .utf8),
           let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)),
           pid > 0, kill(pid, 0) == 0 {
            kill(pid, SIGUSR1)
        }
    }

    @objc private func onToggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            fputs("Failed to toggle Launch at Login: \(error.localizedDescription)\n", stderr)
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
        if audioEnabled {
            startAudioDaemon()
            if warmAsrEnabled { startAsrDaemon() }
        } else {
            stopAudioDaemon()
            stopAsrDaemon()
        }
        updateUI()
    }

    @objc private func onToggleAsr() {
        warmAsrEnabled.toggle()
        if warmAsrEnabled && audioEnabled {
            startAsrDaemon()
        } else {
            stopAsrDaemon()
        }
        updateUI()
    }

    @objc private func onToggleScreen() {
        screenEnabled.toggle()
        if screenEnabled { startScreenDaemon() } else { stopScreenDaemon() }
        updateUI()
    }

    @objc private func onOpenActivityLog() {
        let p = screenDataDir + "/activity.log"
        if !FileManager.default.fileExists(atPath: p) {
            try? FileManager.default.createDirectory(atPath: screenDataDir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: p, contents: Data())
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
    }

    @objc private func onOpenClipsFolder() {
        let p = audioDataDir + "/clips"
        try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
    }

    @objc private func onRestartDaemons() {
        if audioEnabled {
            startAudioDaemon()
            if warmAsrEnabled { startAsrDaemon() }
        }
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
