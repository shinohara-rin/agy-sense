import Darwin
import Foundation

let kStickerDaemonPidPath = "/tmp/agy-sticker-daemon.pid"

func defaultSenseRootDir() -> String {
    if let env = ProcessInfo.processInfo.environment["AGY_SENSE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !env.isEmpty {
        return (env as NSString).expandingTildeInPath
    }
    return FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Application Support/AgySense"
}

func stickerSocketPath() -> String {
    defaultSenseRootDir() + "/sticker.sock"
}

private func printUsage() {
    let usage = """
    Usage:
      agy-sticker open --prompt <text> [--context <text>] [--image <path>] [--title <text>]
                       [--at <unix_ts>] [--target-text <text>] [--target-url <url>]
                       [--target-window <title>] [--target-app <app>]
                       [--x <int> --y <int>] [--anchor auto|free] [--model <name>] [--new]
      agy-sticker send --prompt <text> [--image <path>] [--context <text>] [--id <id>]
      agy-sticker stop [--id <id>]
      agy-sticker summon [--id <id>]
      agy-sticker history [--last <sec>]
      agy-sticker list
      agy-sticker close [--id <id> | --all]
      agy-sticker restart
      agy-sticker quit
      agy-sticker --daemon
    """
    fputs(usage + "\n", stderr)
}

private func setSocketTimeout(_ fd: Int32, timeoutMs: Int) {
    var tv = timeval(
        tv_sec: timeoutMs / 1000,
        tv_usec: __darwin_suseconds_t((timeoutMs % 1000) * 1000)
    )
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

private func connectStickerSocket(timeoutMs: Int) -> Int32? {
    let sockPath = stickerSocketPath()
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    setSocketTimeout(fd, timeoutMs: timeoutMs)

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    let pathBytes = Array(sockPath.utf8)
    guard pathBytes.count < maxLen else {
        close(fd)
        return nil
    }
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
            for i in 0..<pathBytes.count {
                dst[i] = CChar(bitPattern: pathBytes[i])
            }
            dst[pathBytes.count] = 0
        }
    }

    let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            connect(fd, sa, addrLen)
        }
    }
    if rc == 0 {
        return fd
    }
    close(fd)
    return nil
}

private func sendIPC(payload: [String: Any], timeoutMs: Int = 1500) -> (exitCode: Int32, response: String?, unreachableOrTimeout: Bool) {
    guard let fd = connectStickerSocket(timeoutMs: timeoutMs) else {
        return (1, nil, true)
    }
    defer { close(fd) }

    guard var data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
        return (1, "{\"ok\":false,\"error\":\"Failed to encode JSON\"}", false)
    }
    data.append(0x0A)

    let ok = data.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return false }
        var sent = 0
        while sent < data.count {
            let n = write(fd, base.advanced(by: sent), data.count - sent)
            if n <= 0 { return false }
            sent += n
        }
        return true
    }
    guard ok else {
        return (1, nil, true)
    }

    var resp = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = read(fd, &buf, buf.count)
        if n > 0 {
            resp.append(buf, count: n)
            if buf[0..<n].contains(0x0A) { break }
        } else {
            if resp.isEmpty {
                return (1, nil, true)
            }
            break
        }
    }

    if let str = String(data: resp, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty {
        return (0, str, false)
    }
    return (1, nil, true)
}

private func readDaemonPid() -> pid_t? {
    guard let raw = try? String(contentsOfFile: kStickerDaemonPidPath, encoding: .utf8),
          let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
          pid > 1,
          kill(pid, 0) == 0 else { return nil }
    return pid
}

@discardableResult
private func killDaemonIfNeeded() -> Bool {
    guard let pid = readDaemonPid() else {
        unlink(kStickerDaemonPidPath)
        return false
    }
    _ = kill(pid, SIGTERM)
    for _ in 0..<15 {
        if kill(pid, 0) != 0 { break }
        usleep(10_000)
    }
    if kill(pid, 0) == 0 {
        _ = kill(pid, SIGKILL)
        usleep(30_000)
    }
    unlink(kStickerDaemonPidPath)
    unlink(stickerSocketPath())
    return true
}

private func resolveSelfExecutablePath() -> String {
    if let p = Bundle.main.executableURL?.resolvingSymlinksInPath().path,
       FileManager.default.isExecutableFile(atPath: p) {
        return p
    }
    return URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
}

private func ensureStickerDaemonRunning() -> Bool {
    if let fd = connectStickerSocket(timeoutMs: 250) {
        close(fd)
        return true
    }
    // If a stale/hung daemon PID exists without a healthy socket, clear it before respawning
    if readDaemonPid() != nil {
        _ = killDaemonIfNeeded()
    } else {
        unlink(stickerSocketPath())
    }

    let exePath = resolveSelfExecutablePath()
    let logsDir = FileManager.default.homeDirectoryForCurrentUser.path + "/.local/share/agy-sense/logs"
    try? FileManager.default.createDirectory(atPath: logsDir, withIntermediateDirectories: true)
    let logPath = logsDir + "/agy-sticker.log"
    if !FileManager.default.fileExists(atPath: logPath) {
        FileManager.default.createFile(atPath: logPath, contents: Data())
    }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: exePath)
    proc.arguments = ["--daemon"]
    proc.standardInput = FileHandle.nullDevice
    if let fh = FileHandle(forWritingAtPath: logPath) {
        _ = try? fh.seekToEnd()
        proc.standardOutput = fh
        proc.standardError = fh
    } else {
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
    }

    do {
        try proc.run()
    } catch {
        return false
    }

    // Wait up to 2.0s for the standalone daemon socket to accept connections
    for _ in 0..<50 {
        if let fd = connectStickerSocket(timeoutMs: 150) {
            close(fd)
            return true
        }
        usleep(40_000)
    }
    return false
}

enum AgyStickerMain {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first else {
            printUsage()
            exit(2)
        }

        if cmd == "--daemon" || cmd == "daemon" {
            runStickerDaemon()
            exit(0)
        }

        var payload: [String: Any] = ["cmd": cmd]
        var i = 1
        while i < args.count {
            let a = args[i]
            switch a {
            case "--prompt", "-p":
                if i + 1 < args.count { payload["prompt"] = args[i + 1]; i += 2 } else { i += 1 }
            case "--context", "-c":
                if i + 1 < args.count { payload["context"] = args[i + 1]; i += 2 } else { i += 1 }
            case "--image", "-i":
                if i + 1 < args.count { payload["image"] = (args[i + 1] as NSString).expandingTildeInPath; i += 2 } else { i += 1 }
            case "--title", "-t":
                if i + 1 < args.count { payload["title"] = args[i + 1]; i += 2 } else { i += 1 }
            case "--model", "-m":
                if i + 1 < args.count { payload["model"] = args[i + 1]; i += 2 } else { i += 1 }
            case "--anchor":
                if i + 1 < args.count { payload["anchor"] = args[i + 1]; i += 2 } else { i += 1 }
            case "--id":
                if i + 1 < args.count { payload["id"] = args[i + 1]; i += 2 } else { i += 1 }
            case "--x":
                if i + 1 < args.count, let v = Double(args[i + 1]) { payload["x"] = v; i += 2 } else { i += 1 }
            case "--y":
                if i + 1 < args.count, let v = Double(args[i + 1]) { payload["y"] = v; i += 2 } else { i += 1 }
            case "--at":
                if i + 1 < args.count, let v = Double(args[i + 1]) { payload["at"] = v; i += 2 } else { i += 1 }
            case "--target-text":
                if i + 1 < args.count { payload["target_text"] = args[i + 1]; i += 2 } else { i += 1 }
            case "--target-url":
                if i + 1 < args.count { payload["target_url"] = args[i + 1]; i += 2 } else { i += 1 }
            case "--target-window":
                if i + 1 < args.count { payload["target_window"] = args[i + 1]; i += 2 } else { i += 1 }
            case "--target-app":
                if i + 1 < args.count { payload["target_app"] = args[i + 1]; i += 2 } else { i += 1 }
            case "--last":
                if i + 1 < args.count, let v = Double(args[i + 1]) { payload["last"] = v; i += 2 } else { i += 1 }
            case "--new":
                payload["new"] = true; i += 1
            case "--all":
                payload["all"] = true; i += 1
            case "-h", "--help":
                printUsage(); exit(0)
            default:
                if (cmd == "open" || cmd == "send") && payload["prompt"] == nil {
                    payload["prompt"] = a
                }
                i += 1
            }
        }

        switch cmd {
        case "open":
            guard let p = payload["prompt"] as? String, !p.isEmpty else {
                fputs("Error: --prompt is required for 'open'.\n", stderr)
                printUsage()
                exit(2)
            }
            guard ensureStickerDaemonRunning() else {
                fputs("{\"ok\":false,\"error\":\"Failed to start standalone agy-sticker daemon\"}\n", stderr)
                exit(1)
            }
            let res = sendIPC(payload: payload, timeoutMs: 2500)
            if let out = res.response {
                print(out)
                exit(res.exitCode)
            }
            fputs("{\"ok\":false,\"error\":\"Timed out waiting for agy-sticker daemon\"}\n", stderr)
            exit(1)

        case "send":
            guard let p = payload["prompt"] as? String, !p.isEmpty else {
                fputs("Error: --prompt is required for 'send'.\n", stderr)
                printUsage()
                exit(2)
            }
            let res = sendIPC(payload: payload, timeoutMs: 2000)
            if let out = res.response {
                print(out)
                exit(res.exitCode)
            }
            fputs("{\"ok\":false,\"error\":\"agy-sticker daemon is not running\"}\n", stderr)
            exit(1)

        case "stop", "summon":
            let res = sendIPC(payload: payload, timeoutMs: 1500)
            if let out = res.response {
                print(out)
                exit(res.exitCode)
            }
            fputs("{\"ok\":false,\"error\":\"agy-sticker daemon is not running\"}\n", stderr)
            exit(1)

        case "list":
            let res = sendIPC(payload: payload, timeoutMs: 1000)
            if let out = res.response {
                print(out)
                exit(res.exitCode)
            }
            print("{\"ok\":true,\"daemon_running\":false,\"hidden_count\":0,\"edge_orb_visible\":false,\"stickers\":[]}")
            exit(0)

        case "history":
            let res = sendIPC(payload: payload, timeoutMs: 1200)
            if let out = res.response {
                print(out)
                exit(res.exitCode)
            }
            print("{\"ok\":true,\"daemon_running\":false,\"anchors\":[]}")
            exit(0)

        case "close":
            let res = sendIPC(payload: payload, timeoutMs: 800)
            if let out = res.response {
                print(out)
                exit(res.exitCode)
            }
            if (payload["all"] as? Bool) == true {
                let killed = killDaemonIfNeeded()
                print("{\"ok\":true,\"closed\":\"all\",\"force_killed\":\(killed)}")
                exit(0)
            }
            fputs("{\"ok\":false,\"error\":\"agy-sticker daemon unreachable\"}\n", stderr)
            exit(1)

        case "quit", "--stop-daemon":
            _ = sendIPC(payload: ["cmd": "quit"], timeoutMs: 600)
            usleep(60_000)
            _ = killDaemonIfNeeded()
            print("{\"ok\":true,\"quit\":true}")
            exit(0)

        case "restart":
            _ = sendIPC(payload: ["cmd": "quit"], timeoutMs: 600)
            usleep(60_000)
            _ = killDaemonIfNeeded()
            if ensureStickerDaemonRunning() {
                print("{\"ok\":true,\"restarted\":true}")
                exit(0)
            }
            fputs("{\"ok\":false,\"error\":\"Failed to restart agy-sticker daemon\"}\n", stderr)
            exit(1)

        default:
            fputs("Unknown command: \(cmd)\n", stderr)
            printUsage()
            exit(2)
        }
    }
}

AgyStickerMain.main()
