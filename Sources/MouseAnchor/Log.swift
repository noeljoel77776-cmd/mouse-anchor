import Foundation
import os

/// os.Logger for the normal case, plus an opt-in rotating file log for the
/// "it only misbehaves after three hours at my desk" case.
enum Log {
    enum Category: String {
        case app, device, display, cursor, config, menu
    }

    static let subsystem = "com.ataande.MouseAnchor"

    private static var loggers: [Category: Logger] = [:]

    private static func logger(_ category: Category) -> Logger {
        if let existing = loggers[category] { return existing }
        let made = Logger(subsystem: subsystem, category: category.rawValue)
        loggers[category] = made
        return made
    }

    static var fileLoggingEnabled = false

    static func debug(_ category: Category, _ message: String) {
        logger(category).debug("\(message, privacy: .public)")
        append("DEBUG", category, message)
    }

    static func info(_ category: Category, _ message: String) {
        logger(category).info("\(message, privacy: .public)")
        append("INFO", category, message)
    }

    static func error(_ category: Category, _ message: String) {
        logger(category).error("\(message, privacy: .public)")
        append("ERROR", category, message)
    }

    // MARK: - File log

    static var fileURL: URL {
        ConfigurationStore.supportDirectory.appendingPathComponent("mouseanchor.log")
    }

    private static let fileQueue = DispatchQueue(label: subsystem + ".filelog", qos: .utility)
    private static let rotateThreshold = 512 * 1024
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private static func append(_ level: String, _ category: Category, _ message: String) {
        guard fileLoggingEnabled else { return }
        let line = "\(stamp.string(from: Date())) \(level) [\(category.rawValue)] \(message)\n"
        fileQueue.async {
            let url = fileURL
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
            if let size = try? fm.attributesOfItem(atPath: url.path)[.size] as? Int,
               size > rotateThreshold {
                let rolled = url.appendingPathExtension("1")
                try? fm.removeItem(at: rolled)
                try? fm.moveItem(at: url, to: rolled)
            }
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }
}
