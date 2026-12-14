import Foundation

/// A temporary local WAV recording ready for explicit user-initiated handoff.
struct AudioPrompt: Identifiable, Equatable, Sendable {
    let id: UUID
    let url: URL
    let createdAt: Date
    let expiresAt: Date
    let durationSeconds: Double
    let sampleRate: Int
    let byteCount: Int
    let mode: PromptMode
    let transcript: String?

    var formattedDuration: String {
        if durationSeconds >= 60 {
            let minutes = Int(durationSeconds) / 60
            let seconds = Int(durationSeconds.rounded()) % 60
            return String(format: "%dm %02ds", minutes, seconds)
        }
        return String(format: "%.1fs", max(0.1, durationSeconds))
    }
}

enum AudioPromptError: LocalizedError, Equatable {
    case emptyAudio
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyAudio:
            "No audio samples were captured."
        case .writeFailed(let detail):
            "Could not save audio WAV: \(detail)"
        }
    }
}

/// Manages ephemeral WAV files for audio-only and hybrid prompt modes.
///
/// Files live inside a private per-user temporary directory, expire automatically,
/// respect history-off privacy (single ephemeral file with shorter TTL), and are
/// wiped on app termination or Clear History.
final class AudioPromptStore {
    struct Policy: Equatable, Sendable {
        var ttlWhenHistoryOn: TimeInterval = 15 * 60
        var ttlWhenHistoryOff: TimeInterval = 5 * 60
        var maxFilesWhenHistoryOn: Int = 5
        var maxFilesWhenHistoryOff: Int = 1
        var maxBytes: Int = 50 * 1024 * 1024
    }

    let directory: URL
    let policy: Policy

    private let lock = NSLock()
    private let fileManager: FileManager
    private let now: () -> Date
    private var latestPrompt: AudioPrompt?

    private static let filenameDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    init(
        directory: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalDictation/audio-prompts", isDirectory: true),
        policy: Policy = Policy(),
        fileManager: FileManager = .default,
        now: @escaping () -> Date = Date.init
    ) {
        self.directory = directory
        self.policy = policy
        self.fileManager = fileManager
        self.now = now
    }

    /// Saves 16-bit PCM mono WAV via the shared `WAV.encode` encoder and enforces retention.
    @discardableResult
    func save(
        samples: [Float],
        sampleRate: Int = Int(AudioCapture.sampleRate),
        durationSeconds: Double,
        mode: PromptMode,
        transcript: String? = nil,
        saveHistory: Bool
    ) throws -> AudioPrompt {
        guard !samples.isEmpty else { throw AudioPromptError.emptyAudio }

        let wavData = WAV.encode(samples, sampleRate: sampleRate)
        let createdAt = now()
        let ttl = saveHistory ? policy.ttlWhenHistoryOn : policy.ttlWhenHistoryOff
        let id = UUID()
        let stamp = Self.filenameDateFormatter.string(from: createdAt)
        let suffix = id.uuidString.prefix(6).lowercased()
        let url = directory.appendingPathComponent("local-dictation-prompt-\(stamp)-\(suffix).wav")

        lock.lock()
        defer { lock.unlock() }

        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try wavData.write(to: url, options: .atomic)
            try? fileManager.setAttributes(
                [.posixPermissions: 0o600, .modificationDate: createdAt],
                ofItemAtPath: url.path
            )
        } catch {
            throw AudioPromptError.writeFailed(error.localizedDescription)
        }

        let prompt = AudioPrompt(
            id: id,
            url: url,
            createdAt: createdAt,
            expiresAt: createdAt.addingTimeInterval(ttl),
            durationSeconds: durationSeconds,
            sampleRate: sampleRate,
            byteCount: wavData.count,
            mode: mode,
            transcript: transcript
        )
        latestPrompt = prompt
        pruneLocked(saveHistory: saveHistory, keepURL: url)
        return prompt
    }

    /// Returns the most recent temporary WAV prompt if it still exists and has not expired.
    func activePrompt() -> AudioPrompt? {
        lock.lock()
        defer { lock.unlock() }

        guard let prompt = latestPrompt else { return nil }
        let current = now()
        if current >= prompt.expiresAt || !fileManager.fileExists(atPath: prompt.url.path) {
            try? fileManager.removeItem(at: prompt.url)
            latestPrompt = nil
            return nil
        }
        return prompt
    }

    /// Deletes the current temporary WAV prompt immediately.
    func discardLatest() {
        lock.lock()
        defer { lock.unlock() }

        if let prompt = latestPrompt {
            try? fileManager.removeItem(at: prompt.url)
            latestPrompt = nil
        }
    }

    /// Deletes expired files and enforces file count/size caps.
    /// Returns the number of files removed.
    @discardableResult
    func prune(saveHistory: Bool) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return pruneLocked(saveHistory: saveHistory, keepURL: nil)
    }

    /// Deletes all temporary WAV prompt files (used on app launch, app quit, and Clear History).
    func purgeAll() {
        lock.lock()
        defer { lock.unlock() }

        latestPrompt = nil
        guard let files = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        for file in files {
            try? fileManager.removeItem(at: file)
        }
    }

    @discardableResult
    private func pruneLocked(saveHistory: Bool, keepURL: URL?) -> Int {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .creationDateKey]
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        let current = now()
        let ttl = saveHistory ? policy.ttlWhenHistoryOn : policy.ttlWhenHistoryOff
        let maxFiles = max(1, saveHistory ? policy.maxFilesWhenHistoryOn : policy.maxFilesWhenHistoryOff)

        struct FileInfo {
            let url: URL
            let date: Date
            let bytes: Int
        }

        let wavFiles: [FileInfo] = files.compactMap { url in
            guard url.pathExtension.lowercased() == "wav" else { return nil }
            let values = try? url.resourceValues(forKeys: Set(keys))
            let date = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
            let bytes = values?.fileSize ?? 0
            return FileInfo(url: url, date: date, bytes: bytes)
        }.sorted { lhs, rhs in
            if lhs.url == keepURL { return true }
            if rhs.url == keepURL { return false }
            return lhs.date > rhs.date
        }

        var keptCount = 0
        var keptBytes = 0
        var removed = 0

        for item in wavFiles {
            let expired = current.timeIntervalSince(item.date) >= ttl && item.url != keepURL
            let overCount = keptCount >= maxFiles
            let overBytes = keptBytes + item.bytes > policy.maxBytes && item.url != keepURL

            if expired || overCount || overBytes {
                try? fileManager.removeItem(at: item.url)
                if latestPrompt?.url == item.url { latestPrompt = nil }
                removed += 1
            } else {
                keptCount += 1
                keptBytes += item.bytes
            }
        }

        if let latest = latestPrompt {
            let tightenedExpiry = min(latest.expiresAt, latest.createdAt.addingTimeInterval(ttl))
            if current >= tightenedExpiry || !fileManager.fileExists(atPath: latest.url.path) {
                try? fileManager.removeItem(at: latest.url)
                latestPrompt = nil
            } else if tightenedExpiry < latest.expiresAt {
                latestPrompt = AudioPrompt(
                    id: latest.id,
                    url: latest.url,
                    createdAt: latest.createdAt,
                    expiresAt: tightenedExpiry,
                    durationSeconds: latest.durationSeconds,
                    sampleRate: latest.sampleRate,
                    byteCount: latest.byteCount,
                    mode: latest.mode,
                    transcript: latest.transcript
                )
            }
        }

        return removed
    }
}
