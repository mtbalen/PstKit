import Foundation
import MsgKit
@testable import PstKit

/// The public sample files, in the folder `PSTKIT_SAMPLES` names or ~/Developer/Samples/pst. Tests that
/// need them are skipped when they aren't there.
enum Samples {
    static let folder: URL = {
        if let path = ProcessInfo.processInfo.environment["PSTKIT_SAMPLES"] { return URL(fileURLWithPath: path) }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Developer/Samples/pst")
    }()

    static func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
    static var available: Bool { FileManager.default.fileExists(atPath: url("pstsdk-sample1.pst").path) }
    static func bytes(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }
}

/// What reading everything in a file came to.
struct Tally: Equatable, CustomStringConvertible {
    var folders = 0, messages = 0, attachments = 0, embedded = 0, attachmentBytes = 0, failures = 0
    var subjects: [String] = []

    var description: String {
        "\(folders) folders, \(messages) messages, \(attachments) attachments (\(embedded) items), "
            + "\(attachmentBytes) bytes, \(failures) failures"
    }
}

/// Reads every folder, message (as a `MsgMessage`), attached item and attachment's bytes in a file, counting what
/// fails rather than stopping: what the fuzzing runs on damaged files, and the sample tests on whole ones.
func exhaust(_ file: PstFile, keepSubjects: Bool = false) -> Tally {
    var tally = Tally()
    func read(_ message: PstMessage, depth: Int) {
        do {
            let email = try message.email()
            _ = email.textBody
            _ = email.htmlBody
            if keepSubjects { tally.subjects.append(email.subject) }
        } catch { tally.failures += 1 }
        for attachment in message.attachments {
            tally.attachments += 1
            if attachment.isMessage {
                tally.embedded += 1
                if let inner = try? attachment.embeddedMessage() { read(inner, depth: depth + 1) } else { tally.failures += 1 }
            } else if attachment.hasData {
                do { try attachment.stream { tally.attachmentBytes += $0.count } } catch { tally.failures += 1 }
            }
        }
    }
    let tree: [(path: [String], folder: PstFolder)]
    do { tree = try file.folderTree { _, _ in tally.failures += 1 } } catch { tally.failures += 1; return tally }
    tally.folders = tree.count
    for (_, folder) in tree {
        guard let messages = try? folder.messages() else { tally.failures += 1; continue }
        for (_, result) in messages {
            tally.messages += 1
            switch result {
            case .success(let message): read(message, depth: 0)
            case .failure: tally.failures += 1
            }
        }
    }
    _ = try? file.messageRevisions(includeHidden: true)
    return tally
}
