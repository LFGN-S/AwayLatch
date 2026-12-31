import Foundation
import OSLog

extension UUID {
    // Swift's process-randomized hash correlates events within a run only.
    var logID: String { String(UInt(bitPattern: hashValue), radix: 16).prefix(8).description }
}

/// Diagnostics omit device names. Only the local lock history stores display labels.
struct ActivityLog: Sendable {
    struct Lock: Codable, Sendable, Equatable {
        struct Trigger: Codable, Sendable, Equatable {
            let device: String
            let reason: DepartureReason
            let signal: DepartureEvidence?

            init(device: String, reason: DepartureReason, signal: DepartureEvidence) {
                self.device = device
                self.reason = reason
                self.signal = signal
            }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                device = try fields.decode(String.self, forKey: .device)
                reason = try fields.decode(DepartureReason.self, forKey: .reason)
                // A damaged measurement must not hide a valid device and reason.
                signal = try? fields.decode(DepartureEvidence.self, forKey: .signal)
            }
        }

        let date: Date
        let confirmed: Bool
        let retried: Bool
        let usingSaver: Bool
        let triggers: [Trigger]
    }

    struct History: Sendable, Equatable {
        let records: [Lock]
        fileprivate let modified: Date?
        fileprivate let size: Int
    }

    private struct Timestamp: Decodable { let date: Date }
    private static let historyFile = "locks-v3.jsonl"
    static let retention: TimeInterval = 14 * 24 * 60 * 60
    static let historyLimit = 10
    static let directory = URL.applicationSupportDirectory.appending(path: "AwayLatch/Logs", directoryHint: .isDirectory)
    private static let queue = DispatchQueue(label: "AwayLatch.activity", qos: .utility)
    private static let storageLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "AwayLatch", category: "Storage")
    private let category: String
    private let logger: Logger

    init(category: String) {
        self.category = category
        logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "io.github.lfgn-s.awaylatch", category: category)
    }

    func notice(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        write("NOTICE", message)
    }

    func debug(_ message: String) {
        logger.debug("\(message, privacy: .public)")
        write("DEBUG", message)
    }

    func warning(_ message: String) {
        logger.warning("\(message, privacy: .public)")
        write("WARN", message)
    }

    func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        write("ERROR", message)
    }

    private func write(_ level: String, _ message: String) {
        let stamp = Date().ISO8601Format()
        let line = "\(stamp) [\(level)] [\(category)] \(message)\n"
        Self.queue.async {
            Self.append(Data(line.utf8), to: "\(stamp.prefix(10)).log")
        }
    }

    static func record(_ lock: Lock) {
        queue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            do {
                var line = try encoder.encode(lock)
                line.append(10)
                append(line, to: historyFile)
            } catch { report(error) }
        }
    }

    private static func report(_ error: Error) {
        storageLog.error("Local event storage error. Code=\((error as NSError).code)")
    }

    private static func append(_ data: Data, to file: String) {
        let path = directory.appending(path: file)
        do {
            if !FileManager.default.fileExists(atPath: path.path) {
                try prepareDirectory()
                guard FileManager.default.createFile(atPath: path.path, contents: nil,
                                                     attributes: [.posixPermissions: 0o600]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            let handle = try FileHandle(forWritingTo: path)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch { report(error) }
    }

    private static func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    // Use the existing monitoring watchdog for housekeeping, never a separate wakeup.
    @MainActor private static var nextCleanup = Date.distantPast
    @MainActor static func maintain(force: Bool = false) {
        let date = Date()
        guard force || date >= nextCleanup || nextCleanup.timeIntervalSince(date) > 3600 else { return }
        nextCleanup = date.addingTimeInterval(3600)
        queue.async {
            do { try clean(directory, now: date) }
            catch { report(error) }
        }
    }

    static func history(reusing cached: History?, _ completion: @escaping @MainActor @Sendable (History?) -> Void) {
        queue.async {
            do {
                let snapshot = try recentLocks(in: directory, now: Date(), reusing: cached)
                DispatchQueue.main.async { completion(snapshot) }
            } catch {
                report(error)
                DispatchQueue.main.async { completion(nil) }
            }
        }
    }

    // The serial queue checks file metadata before decoding any new records.
    static func recentLocks(in folder: URL, now: Date, reusing cached: History? = nil) throws -> History {
        let file = folder.appending(path: historyFile)
        guard FileManager.default.fileExists(atPath: file.path) else {
            return History(records: [], modified: nil, size: 0)
        }
        let flags = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey])
        guard flags.isRegularFile == true, flags.isSymbolicLink != true else { throw CocoaError(.fileReadUnknown) }
        let modified = flags.contentModificationDate
        let size = flags.fileSize ?? 0
        let cutoff = now.addingTimeInterval(-retention)
        if let cached, modified != nil, cached.modified == modified, cached.size == size {
            return History(records: cached.records.filter { $0.date >= cutoff }, modified: modified, size: size)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        var records = [Lock]()
        for line in data.split(separator: 10).reversed() {
            guard let lock = try? decoder.decode(Lock.self, from: line),
                  lock.date >= cutoff, !lock.triggers.isEmpty else { continue }
            records.append(lock)
            if records.count == historyLimit { break }
        }
        return History(records: records, modified: modified, size: size)
    }

    // Only touch our own dated files. Trim the oldest partial day, not just whole days.
    static func clean(_ folder: URL, now: Date) throws {
        let fm = FileManager.default
        if folder == directory { try prepareDirectory() }
        let cutoff = now.addingTimeInterval(-retention)
        let stamp = cutoff.ISO8601Format()
        let oldest = String(stamp.prefix(10)) + ".log"
        let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for file in files {
            let name = file.lastPathComponent
            let history = name == historyFile
            guard history || (name <= oldest && name.range(of: #"^\d{4}-\d\d-\d\d\.log$"#, options: .regularExpression) != nil) else { continue }
            let flags = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard flags.isRegularFile == true, flags.isSymbolicLink != true else { continue }
            if !history && name < oldest {
                try fm.removeItem(at: file)
                continue
            }
            let data = try Data(contentsOf: file)
            var kept = Data()
            for line in data.split(separator: 10) {
                if history {
                    guard let stamp = try? decoder.decode(Timestamp.self, from: line), stamp.date >= cutoff else { continue }
                } else if line.prefix(20).lexicographicallyPrecedes(stamp.utf8) {
                    continue
                }
                kept.append(contentsOf: line)
                kept.append(10)
            }
            if kept.isEmpty {
                try fm.removeItem(at: file)
            } else if kept != data {
                try kept.write(to: file, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
        }
    }

    static func flush() { queue.sync {} }
}
