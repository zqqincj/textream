import Foundation

/// Stores privacy-conscious lifecycle diagnostics without script or audio content.
final class PiPDiagnostics: @unchecked Sendable {
    static let shared = PiPDiagnostics()

    let fileURL: URL
    private let lock = NSLock()
    private let formatter = ISO8601DateFormatter()

    private init() {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        fileURL = directory.appendingPathComponent("Textream-PiP-Diagnostics.log")
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        log("Diagnostics initialized")
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        try? Data().write(to: fileURL, options: .atomic)
    }

    func log(_ message: String) {
        lock.lock()
        defer { lock.unlock() }

        let line = formatter.string(from: Date()) + "  " + message + "\n"
        let data = Data(line.utf8)
        let currentSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if currentSize > 512 * 1024 {
            try? Data().write(to: fileURL, options: .atomic)
        }
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            try? handle.close()
        }
    }
}
