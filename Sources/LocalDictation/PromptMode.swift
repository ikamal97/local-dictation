import Foundation

/// How a dictation take is processed and handed off.
enum PromptMode: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Default behavior: transcribe, clean up, and paste text at the cursor.
    case transcript
    /// Capture a local 16 kHz mono WAV file for explicit user-initiated attachment.
    case audioOnly
    /// Insert the cleaned transcript AND produce a local WAV file for explicit attachment.
    case hybrid

    var id: String { rawValue }

    var title: String {
        switch self {
        case .transcript: "Transcript"
        case .audioOnly: "Audio only (WAV)"
        case .hybrid: "Transcript + Audio"
        }
    }

    var shortTitle: String {
        switch self {
        case .transcript: "Transcript"
        case .audioOnly: "Audio WAV"
        case .hybrid: "Hybrid"
        }
    }

    var badgeLabel: String? {
        switch self {
        case .transcript: nil
        case .audioOnly: "WAV"
        case .hybrid: "TXT+WAV"
        }
    }

    var processingLabel: String {
        switch self {
        case .transcript, .hybrid: "Transcribing"
        case .audioOnly: "Saving WAV"
        }
    }

    var capturesAudioPrompt: Bool { self != .transcript }
    var transcribesText: Bool { self != .audioOnly }

    /// Default Fn behavior always stays Transcript unless audio prompt modes are opted in.
    static func effectiveFnMode(audioPromptEnabled: Bool, configured: PromptMode) -> PromptMode {
        audioPromptEnabled ? configured : .transcript
    }
}

/// Pure decision logic for finishing a take across all prompt modes.
enum PromptCompletionPlan: Equatable, Sendable {
    case noAudio
    case noSpeech
    case deliver(insertText: Bool, saveAudioPrompt: Bool, recordHistory: Bool, recordTestingAudio: Bool)

    static func evaluate(
        mode: PromptMode,
        noAudio: Bool,
        hasDetectedSpeech: Bool,
        fittedText: String,
        hasAudioSamples: Bool,
        saveHistory: Bool,
        saveAudio: Bool
    ) -> PromptCompletionPlan {
        guard !noAudio else { return .noAudio }
        let hasText = !fittedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        switch mode {
        case .transcript:
            guard hasText else { return .noSpeech }
            return .deliver(
                insertText: true,
                saveAudioPrompt: false,
                recordHistory: saveHistory,
                recordTestingAudio: saveHistory && saveAudio
            )

        case .audioOnly:
            guard hasDetectedSpeech, hasAudioSamples else { return .noSpeech }
            return .deliver(
                insertText: false,
                saveAudioPrompt: true,
                recordHistory: false,
                recordTestingAudio: false
            )

        case .hybrid:
            guard hasText || (hasDetectedSpeech && hasAudioSamples) else { return .noSpeech }
            return .deliver(
                insertText: hasText,
                saveAudioPrompt: hasAudioSamples,
                recordHistory: hasText && saveHistory,
                recordTestingAudio: hasText && saveHistory && saveAudio
            )
        }
    }
}
