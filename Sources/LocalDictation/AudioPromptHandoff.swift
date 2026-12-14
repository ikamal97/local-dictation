import AppKit
import Foundation

/// Explicit user-initiated handoff actions for local WAV audio prompts.
///
/// Never drives external app UIs, never sends synthetic paste/submit keys for audio files,
/// and never substitutes a plain text path for a real file attachment.
enum AudioPromptHandoff {
    enum Result: Equatable {
        case copiedFile(URL)
        case revealedInFinder(URL)
        case unavailable(String)
    }

    /// Places the local WAV file URL onto `pasteboard` as a native file object (`public.file-url`).
    /// Does not modify `pasteboard` if the WAV file is missing or expired.
    @discardableResult
    static func copyFileToPasteboard(
        _ url: URL,
        pasteboard: NSPasteboard = .general,
        fileManager: FileManager = .default
    ) -> Result {
        guard fileManager.fileExists(atPath: url.path) else {
            return .unavailable("Audio prompt expired or missing")
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([url as NSURL]) else {
            return .unavailable("Could not copy WAV file to clipboard")
        }
        return .copiedFile(url)
    }

    /// Reveals and selects the local WAV file in Finder as a reliable manual attach fallback.
    @discardableResult
    static func revealInFinder(
        _ url: URL,
        fileManager: FileManager = .default,
        revealer: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    ) -> Result {
        guard fileManager.fileExists(atPath: url.path) else {
            return .unavailable("Audio prompt expired or missing")
        }
        revealer([url])
        return .revealedInFinder(url)
    }

    /// Creates a drag provider for a live WAV file without substituting a plain text path.
    static func dragItemProvider(for url: URL, fileManager: FileManager = .default) -> NSItemProvider? {
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return NSItemProvider(object: url as NSURL)
    }
}
