import Foundation

/// Tiny append-only log: ~/Library/Logs/ObsbotOverlay.log and stderr.
public enum Log {
    private static let queue = DispatchQueue(label: "obsbot.log")
    nonisolated(unsafe) public static var echoToStderr = true
    private static let url: URL = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("ObsbotOverlay.log")
    }()
    private static let fmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()

    public static func write(_ message: @autoclosure () -> String) {
        let line = "\(fmt.string(from: Date())) \(message())\n"
        queue.async {
            if echoToStderr { FileHandle.standardError.write(line.data(using: .utf8)!) }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
            } else {
                try? line.data(using: .utf8)!.write(to: url)
            }
        }
    }

    public static var path: String { url.path }
}
