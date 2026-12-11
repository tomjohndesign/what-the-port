import CryptoKit
import Foundation

/// Sends a conversation to the cloud in two parts, so most of it goes while
/// Claude is still writing it on the Mac. Transcripts can be hundreds of
/// megabytes, and Claude Code only appends to them, so the second part is
/// usually a few lines.
struct ConversationCopy: Equatable {
    let session: String
    let transcript: URL
    /// How much of the transcript went in the first part, and its hash, to
    /// notice one Claude rewrote since.
    private let sentBytes: Int
    private let sentHash: Data
    /// Files in the session's folder (subagent transcripts, saved tool
    /// output) that went in the first part.
    private let sentFiles: [String: Stamp]

    private struct Stamp: Equatable { let size: Int; let modified: Date? }

    /// Copies the conversation as it is now into `folder`.
    static func start(session: String, transcript: URL, into folder: URL) throws -> ConversationCopy {
        let manager = FileManager.default
        let copy = folder.appendingPathComponent("\(session).jsonl")
        try manager.copyItem(at: transcript, to: copy)
        // Measured on the copy, which Claude isn't writing to.
        let (bytes, hash) = try measure(copy)
        let files = files(of: transcript)
        try send(files.keys.sorted(), of: transcript, session: session, into: folder)
        return ConversationCopy(session: session, transcript: transcript, sentBytes: bytes, sentHash: hash, sentFiles: files)
    }

    /// Copies what was added since `start` into `folder`, once Claude has
    /// stopped. Returns the transcript's final size: the cloud's turns come after it.
    func finish(into folder: URL) throws -> Int {
        let total = try FileManager.default.attributesOfItem(atPath: transcript.path)[.size] as? Int ?? 0
        if total >= sentBytes, try Self.measure(transcript, upTo: sentBytes).hash == sentHash {
            if total > sentBytes {
                let handle = try FileHandle(forReadingFrom: transcript)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(sentBytes))
                try (handle.read(upToCount: total - sentBytes) ?? Data()).write(to: folder.appendingPathComponent("\(session).tail"))
            }
        } else {
            try FileManager.default.copyItem(at: transcript, to: folder.appendingPathComponent("\(session).jsonl"))
        }
        let changed = Self.files(of: transcript).filter { sentFiles[$0.key] != $0.value }.keys.sorted()
        try Self.send(changed, of: transcript, session: session, into: folder)
        return total
    }

    private static func measure(_ file: URL, upTo limit: Int = .max) throws -> (bytes: Int, hash: Data) {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        var bytes = 0
        while bytes < limit, let chunk = try handle.read(upToCount: min(4 * 1024 * 1024, limit - bytes)), !chunk.isEmpty {
            hash.update(data: chunk)
            bytes += chunk.count
        }
        return (bytes, Data(hash.finalize()))
    }

    private static func files(of transcript: URL) -> [String: Stamp] {
        let folder = transcript.deletingPathExtension().resolvingSymlinksInPath()
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return [:] }
        var files: [String: Stamp] = [:]
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let path = file.resolvingSymlinksInPath().path
            guard path.hasPrefix(folder.path + "/") else { continue }
            files[String(path.dropFirst(folder.path.count + 1))] = Stamp(size: values.fileSize ?? 0, modified: values.contentModificationDate)
        }
        return files
    }

    private static func send(_ files: [String], of transcript: URL, session: String, into folder: URL) throws {
        let manager = FileManager.default
        let source = transcript.deletingPathExtension()
        for file in files {
            let target = folder.appendingPathComponent(session).appendingPathComponent(file)
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Claude may have removed a temporary file since it was listed.
            do { try manager.copyItem(at: source.appendingPathComponent(file), to: target) } catch CocoaError.fileReadNoSuchFile {}
        }
    }
}
