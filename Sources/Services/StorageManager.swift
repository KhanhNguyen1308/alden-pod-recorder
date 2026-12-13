import AVFoundation
import Foundation

final class StorageManager {
    static let shared = StorageManager()

    private let ioQueue = DispatchQueue(label: "dev.local.podrecorder.storage")
    private let fm = FileManager.default
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private init() {
        ensureBaseDirectories()
    }

    var documentsURL: URL {
        fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var rejectedURL: URL {
        documentsURL.appendingPathComponent("_rejected", isDirectory: true)
    }

    var micTestURL: URL {
        documentsURL.appendingPathComponent("mic_test", isDirectory: true)
    }

    var backgroundURL: URL {
        documentsURL.appendingPathComponent("background", isDirectory: true)
    }

    var depthCalibrationURL: URL {
        documentsURL.appendingPathComponent("depth_calibration", isDirectory: true)
    }

    var manifestURL: URL {
        documentsURL.appendingPathComponent("manifest.jsonl")
    }

    var eventsURL: URL {
        documentsURL.appendingPathComponent("events.jsonl")
    }

    var thermalLogURL: URL {
        documentsURL.appendingPathComponent("thermal_log.jsonl")
    }

    var splitRegistryURL: URL {
        documentsURL.appendingPathComponent("split_registry.json")
    }

    var micTestReportURL: URL {
        documentsURL.appendingPathComponent("mic_test_report.json")
    }

    func ensureBaseDirectories() {
        for dir in [rejectedURL, micTestURL, backgroundURL, depthCalibrationURL] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    func sessionAudioDirectory(sessionId: String) -> URL {
        let safe = sanitizeFileComponent(sessionId)
        let dir = documentsURL
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(safe, isDirectory: true)
            .appendingPathComponent("audio", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func backgroundSessionDirectory(sessionId: String) -> URL {
        let safe = sanitizeFileComponent(sessionId)
        let dir = backgroundURL.appendingPathComponent(safe, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func depthCalibrationSessionDirectory(sessionId: String) -> URL {
        let safe = sanitizeFileComponent(sessionId)
        let dir = depthCalibrationURL.appendingPathComponent(safe, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func saveDepthCalibrationMetadata(_ metadata: DepthCalibrationMetadata, to url: URL) {
        ioQueue.async {
            do {
                let pretty = JSONEncoder()
                pretty.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try pretty.encode(metadata)
                try data.write(to: url, options: .atomic)
            } catch {
                // Keep UI responsive if metadata write fails
            }
        }
    }

    func sanitizeFileComponent(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let scalars = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let s = String(scalars)
        return s.isEmpty ? "session" : s
    }

    func appendManifest(_ entry: ManifestEntry) {
        appendJSONLine(entry, to: manifestURL)
    }

    func appendEvent(type: String, detail: String, micActual: String? = nil, orientationActual: String? = nil) {
        let entry = EventLogEntry(
            timestamp: Self.isoTimestamp(),
            event_type: type,
            detail: detail,
            mic_actual: micActual,
            orientation_actual: orientationActual
        )
        appendJSONLine(entry, to: eventsURL)
    }

    func appendThermal(_ entry: ThermalLogEntry) {
        appendJSONLine(entry, to: thermalLogURL)
    }

    private func appendJSONLine<T: Encodable>(_ value: T, to url: URL) {
        ioQueue.async {
            do {
                var data = try self.encoder.encode(value)
                data.append(0x0A) // newline
                if self.fm.fileExists(atPath: url.path) {
                    let handle = try FileHandle(forWritingTo: url)
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                    try handle.close()
                } else {
                    try data.write(to: url, options: .atomic)
                }
            } catch {
                // Keep recording loop resilient if logging fails
            }
        }
    }

    func saveMicTestReport(_ report: MicTestReport) {
        ioQueue.async {
            do {
                let pretty = JSONEncoder()
                pretty.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try pretty.encode(report)
                try data.write(to: self.micTestReportURL, options: .atomic)
            } catch {
                // Ignore write error in UI flow
            }
        }
    }

    func loadSplitRegistry() -> [String: String] {
        guard let data = try? Data(contentsOf: splitRegistryURL),
              let dict = try? decoder.decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    func findSplitConflicts(templateIds: [String], targetSplit: SplitType) -> [(String, String)] {
        let registry = loadSplitRegistry()
        var conflicts: [(String, String)] = []
        var seen = Set<String>()
        for tid in templateIds {
            if seen.contains(tid) { continue }
            seen.insert(tid)
            if let existing = registry[tid], existing != targetSplit.rawValue {
                conflicts.append((tid, existing))
            }
        }
        return conflicts
    }

    func registerTemplates(templateIds: [String], split: SplitType) {
        ioQueue.sync {
            var registry = self.loadSplitRegistry()
            for tid in templateIds {
                registry[tid] = split.rawValue
            }
            if let data = try? JSONEncoder().encode(registry) {
                try? data.write(to: self.splitRegistryURL, options: .atomic)
            }
        }
    }

    func moveToRejected(fileURL: URL) -> URL? {
        ensureBaseDirectories()
        let baseName = fileURL.deletingPathExtension().lastPathComponent
        let ext = fileURL.pathExtension.isEmpty ? "wav" : fileURL.pathExtension
        let stamp = String(Int(Date().timeIntervalSince1970 * 1000))
        var dst = rejectedURL.appendingPathComponent("\(baseName)_\(stamp).\(ext)")
        var counter = 1
        while fm.fileExists(atPath: dst.path) {
            dst = rejectedURL.appendingPathComponent("\(baseName)_\(stamp)_\(counter).\(ext)")
            counter += 1
        }
        do {
            try fm.moveItem(at: fileURL, to: dst)
            return dst
        } catch {
            do {
                try fm.copyItem(at: fileURL, to: dst)
                return dst
            } catch {
                return nil
            }
        }
    }

    func relativePath(for url: URL) -> String {
        let root = documentsURL.standardizedFileURL.path
        let full = url.standardizedFileURL.path
        if full.hasPrefix(root + "/") {
            return String(full.dropFirst(root.count + 1))
        }
        return url.lastPathComponent
    }

    static func verifyWavFormat(url: URL) -> Bool {
        do {
            let file = try AVAudioFile(forReading: url)
            let fmt = file.fileFormat
            let settings = fmt.settings
            let formatID = (settings[AVFormatIDKey] as? NSNumber)?.uint32Value
            let bitDepth = (settings[AVLinearPCMBitDepthKey] as? NSNumber)?.intValue
            let isFloat = (settings[AVLinearPCMIsFloatKey] as? NSNumber)?.boolValue ?? true
            return fmt.sampleRate == 16000.0
                && fmt.channelCount == 1
                && formatID == kAudioFormatLinearPCM
                && bitDepth == 16
                && isFloat == false
                && file.length > 0
        } catch {
            return false
        }
    }

    static func isoTimestamp() -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt.string(from: Date())
    }

    static func thermalStateString() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    static func defaultSessionId(prefix: String) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd_HHmmss"
        return "\(prefix)_\(fmt.string(from: Date()))"
    }
}
