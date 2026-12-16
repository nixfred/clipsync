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

// ---------- CLI subcommands (--cc, --guard <expected_cc>) ----------
let args = CommandLine.arguments
if args.count >= 2 {
    switch args[1] {
    case "--cc":
        print(pb.changeCount)
        exit(0)
    case "--guard":
        guard args.count >= 3, let expected = Int(args[2]) else {
            fputs("usage: ucwatch --guard <changeCount>\n", stderr)
            exit(64)
        }
        if isBusyFresh() {
            exit(42)
        }
        let cur = pb.changeCount
        if cur != expected {
            exit(42)
        }
        exit(0)
    default:
        fputs("usage: ucwatch [--cc | --guard <changeCount>]\n", stderr)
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
    autoreleasepool {
        let cc = pb.changeCount
        if cc != seen {
            // Publish the new changeCount immediately before materializing so Linux peers
            // see the pasteboard moved right away and hold any pending Linux->Mac pushes.
            if originMatches(cc) {
                seen = cc
                publish(seen)
            } else {
                setBusy(cc)
                publish(cc)
                materialize()
                seen = pb.changeCount   // a materialized Universal Clipboard item may bump it; re-read
                publish(seen)
                clearBusy()
            }
        } else if Date().timeIntervalSince(lastBeat) >= 2 {
            publish(cc)
        }
    }
    usleep(250_000)
}
