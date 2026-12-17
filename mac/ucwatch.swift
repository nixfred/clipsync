// ucwatch — lightweight Universal Clipboard watcher and pasteboard guard for macOS
// (LaunchAgent com.clipsync.ucpull).
//
// Modes:
//   ucwatch               Daemon: polls NSPasteboard.changeCount every 0.25s (an in-process
//                         integer read: zero osascript, zero TCC, zero pasteboard data access
//                         while idle). When changeCount moves:
//                           1. Immediately creates /tmp/.clipsync.busy and publishes the new
//                              changeCount to /tmp/.clipsync.cc so Linux peers pause pushes
//                              and never stomp an in-flight Universal Clipboard fetch.
//                           2. Unless /tmp/.clipsync.origin proves this changeCount came from
//                              a local Linux->Mac push, runs one GUI-session osascript read
//                              of text, «class furl», and «class PNGf» (with a hard timeout
//                              so a stalled Universal Clipboard promise can never wedge the
//                              daemon), waking Apple's lazy Universal Clipboard fetch.
//                              STRICTLY READ-ONLY on the pasteboard.
//                           3. Re-reads changeCount, publishes it, and removes the busy file.
//   ucwatch --cc          Prints live NSPasteboard.general.changeCount and exits 0.
//   ucwatch --kind <cc>   Check available types without rendering every representation.
//   ucwatch --read <cc>   Write raw PNG or UTF-8 to stdout for the same generation.
//                         42 means retry, 64 selects the legacy format reader.
//   ucwatch --guard <cc>  Exits 0 only if not busy AND live changeCount == <cc>; else 42.
//                         Called right before Linux->Mac pbcopy/set-clipboard so a concurrent
//                         Mac or iPhone copy is never overwritten.
//
// Build on Mac: swiftc -O ucwatch.swift -o ucwatch
import AppKit
import Darwin
import Foundation

let ccPath = "/tmp/.clipsync.cc"
let busyPath = "/tmp/.clipsync.busy"
let originPath = "/tmp/.clipsync.origin"
let materializeTimeoutSecs: Double = 12.0
let busyFreshSecs: Double = 15.0
let pb = NSPasteboard.general

func logErr(_ msg: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    let line = "\(ts) ucwatch: \(msg)\n"
    FileHandle.standardError.write(Data(line.utf8))
}

func writeAtomic(_ path: String, content: String) {
    let tmp = "\(path).tmp.\(getpid())"
    if (try? content.write(toFile: tmp, atomically: false, encoding: .utf8)) != nil {
        if rename(tmp, path) != 0 {
            unlink(tmp)
        }
    }
}

func isBusyFresh() -> Bool {
    var st = stat()
    guard stat(busyPath, &st) == 0 else { return false }
    let age = Date().timeIntervalSince1970 - Double(st.st_mtimespec.tv_sec)
    return age >= -2.0 && age < busyFreshSecs
}

func originMatches(_ cc: Int) -> Bool {
    guard let raw = try? String(contentsOfFile: originPath, encoding: .utf8) else { return false }
    let first = raw.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).first
    return first.flatMap { Int($0) } == cc
}

// Unlike AppleScript's "clipboard info", querying types doesn't convert an
// image to every format an app could paste. Keep file URLs on the sips path.
func nativeKind(_ board: NSPasteboard) -> String? {
    let types = board.types ?? []
    if types.contains(.fileURL) { return "furl" }
    if types.contains(.png) { return "PNGf" }
    if types.contains(.string) || types.contains(.URL) { return "utf8" }
    return nil
}

func nativeData(_ board: NSPasteboard, kind: String) -> Data? {
    switch kind {
    case "PNGf": return board.data(forType: .png)
    case "utf8":
        guard let value = board.string(forType: .string) ?? board.string(forType: .URL) else { return nil }
        return Data(value.utf8)
    default: return nil
    }
}

// ---------- CLI subcommands ----------
let args = CommandLine.arguments
if args.count >= 2 {
    switch args[1] {
    case "--cc":
        print(pb.changeCount)
        exit(0)
    case "--guard", "--kind", "--read":
        guard args.count >= 3, let expected = Int(args[2]) else {
            fputs("usage: ucwatch --guard|--kind|--read <changeCount>\n", stderr)
            exit(64)
        }
        if isBusyFresh() {
            exit(42)
        }
        let cur = pb.changeCount
        if cur != expected {
            exit(42)
        }
        if args[1] == "--guard" { exit(0) }
        guard let kind = nativeKind(pb) else { exit(64) }
        if args[1] == "--kind" {
            guard pb.changeCount == expected else { exit(42) }
            print("native:\(kind)")
            exit(0)
        }
        // A provider can advertise a type before its data is ready. Never
        // serialize an incomplete or superseded item as a successful read.
        guard let bytes = nativeData(pb, kind: kind), !bytes.isEmpty,
              pb.changeCount == expected, !isBusyFresh() else { exit(42) }
        FileHandle.standardOutput.write(bytes)
        exit(0)
    default:
        fputs("usage: ucwatch [--cc | --guard|--kind|--read <changeCount>]\n", stderr)
        exit(64)
    }
}

// ---------- Daemon mode ----------
var seen = -1
var lastBeat = Date.distantPast

func publish(_ cc: Int) {
    writeAtomic(ccPath, content: "\(cc)\n")
    lastBeat = Date()
}

func setBusy(_ cc: Int) {
    writeAtomic(busyPath, content: "\(cc)\n")
}

func clearBusy() {
    unlink(busyPath)
}

func materialize() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = [
        "-e", "try", "-e", "set t to the clipboard", "-e", "end try",
        "-e", "try", "-e", "set f to the clipboard as «class furl»", "-e", "end try",
        "-e", "try", "-e", "set p to the clipboard as «class PNGf»", "-e", "end try",
        "-e", "return \"\""
    ]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice

    let sem = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in sem.signal() }

    do {
        try p.run()
    } catch {
        logErr("failed to launch osascript: \(error)")
        return
    }

    if sem.wait(timeout: .now() + materializeTimeoutSecs) == .timedOut {
        logErr("osascript materialize timed out after \(Int(materializeTimeoutSecs))s (pid=\(p.processIdentifier)) — terminating")
        p.terminate()
        if sem.wait(timeout: .now() + 2.0) == .timedOut {
            kill(p.processIdentifier, SIGKILL)
            _ = sem.wait(timeout: .now() + 2.0)
        }
    }
}

signal(SIGPIPE, SIG_IGN)
clearBusy()

while true {
    var retryNow = false
    autoreleasepool {
        let cc = pb.changeCount
        if cc != seen {
            // Publish the new changeCount immediately before materializing so Linux peers
            // see the pasteboard moved right away and hold any pending Linux->Mac pushes.
            if originMatches(cc) {
                seen = cc
                publish(seen)
                clearBusy()
            } else {
                setBusy(cc)
                publish(cc)
                materialize()
                // A second copy may have arrived during the blocking read.
                // Keep the guard up and let the next iteration fetch it too.
                seen = cc
                let current = pb.changeCount
                publish(current)
                retryNow = current != seen
                if !retryNow { clearBusy() }
            }
        } else if Date().timeIntervalSince(lastBeat) >= 2 {
            publish(cc)
        }
    }
    if !retryNow { usleep(250_000) }
}
