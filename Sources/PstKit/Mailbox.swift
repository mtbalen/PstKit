import Foundation
import MsgKit

public struct MailboxMessage: Sendable {
    /// A location within this version of the mailbox. For mbox this is the envelope's byte offset; for a PST or OST,
    /// the folder path and the message's node id ("Inbox/Projects/2097252"), which stays the same across versions.
    public let location: String
    public let message: MsgMessage

    public func citation(in mailbox: URL) -> String {
        [mailbox.lastPathComponent, location, message.subject].filter { !$0.isEmpty }.joined(separator: " › ")
    }

    public func attachmentCitation(at index: Int, in mailbox: URL) -> String? {
        guard message.attachments.indices.contains(index) else { return nil }
        let name = message.attachments[index].fileName ?? "attachment"
        return "\(citation(in: mailbox)) › \(index + 1). \(name)"
    }
}

public enum MailboxError: Error, Equatable {
    case unsupportedFormat, invalidMbox, messageTooLarge, decoderUnavailable
    case conversionFailed(Int32)
}

public enum MailboxReader {
    public static func visit(
        _ mailbox: URL, maximumMessageBytes: Int = 256 << 20,
        _ body: (MailboxMessage) throws -> Void
    ) throws {
        guard maximumMessageBytes > 0 else { throw MailboxError.messageTooLarge }
        func deliver(_ location: String, _ bytes: Data) throws {
            try body(MailboxMessage(location: location, message: try EmlReader.read(bytes)))
        }
        switch mailbox.pathExtension.lowercased() {
        case "mbox":
            try Mbox.read(mailbox, limit: maximumMessageBytes, deliver)
        case "pst", "ost":
            // Messages that can't be read are skipped: one damaged message shouldn't cost the mailbox.
            let file = try PstFile(contentsOf: mailbox)
            for (path, folder) in try file.folderTree() {
                for (nid, result) in (try? folder.messages()) ?? PstMessages(file: file, ids: []) {
                    try Task.checkCancellation()
                    guard let message = try? result.get(), (message.size ?? 0) <= maximumMessageBytes,
                          let email = try? message.email() else { continue }
                    try body(MailboxMessage(location: (path + [nid.description]).joined(separator: "/"),
                                            message: email))
                }
            }
        default:
            throw MailboxError.unsupportedFormat
        }
    }
}
