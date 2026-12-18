import Foundation
import os

/// Logs what the photo pipeline does, so problems on the phone show up in the device console
/// (Console.app, or `xcrun devicectl … --console` for the self-test) instead of failing silently.
enum Diag {
    static let logger = Logger(subsystem: "app.photoautoedit.ios", category: "pipeline")
    /// Also printed to stdout while the self-test runs, so `devicectl --console` shows it.
    nonisolated(unsafe) static var echo = ProcessInfo.processInfo.arguments.contains("-selftest")

    static func log(_ message: String) {
        logger.log("\(message, privacy: .public)")
        if echo { print("[MyTune] \(message)"); fflush(stdout) }
        append(message)
    }

    /// The last ~200 KB of messages also go to Documents/diagnostics.log on the phone, so a
    /// problem seen while using the app can be read afterwards (numbers only, never photos).
    private static let fileLock = NSLock()
    private static func append(_ message: String) {
        guard Bundle.main.bundleIdentifier != nil,
              let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = folder.appendingPathComponent("diagnostics.log")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        fileLock.lock(); defer { fileLock.unlock() }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            if let size = try? handle.seekToEnd(), size > 200_000 {
                try? handle.close()
                let old = (try? Data(contentsOf: url)) ?? Data()
                try? (old.suffix(100_000) + Data(line.utf8)).write(to: url)
                return
            }
            handle.write(Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    static func error(_ what: String, _ error: Error) {
        log("ERROR \(what): \(error)")
    }
}
