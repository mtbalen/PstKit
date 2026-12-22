import CryptoKit
import Foundation
import MsgKit
@testable import PstKit
import Testing

/// The public samples, each read whole. The counts were taken from PstKit and checked where other projects' tests say
/// what the same files hold (pst-extractor's for the Enron PST and the Outlook.com OST, java-libpst's for the 2013 OST
/// and the distribution list).
@Suite(.enabled(if: Samples.available, "the public samples aren't in ~/Developer/Samples/pst"))
struct SampleTests {
    struct Expected: Sendable, CustomTestStringConvertible {
        var name: String
        var format: PstFormat
        var kind: PstKind = .pst
        var folders: Int, messages: Int, attachments: Int, embedded: Int = 0, bytes: Int = 0
        var testDescription: String { name }
    }

    static let expected: [Expected] = [
        .init(name: "pstsdk-sample1.pst", format: .unicode, folders: 2, messages: 1, attachments: 1, bytes: 93142),
        .init(name: "pstsdk-sample2.pst", format: .ansi, folders: 2, messages: 1, attachments: 1, bytes: 93142),
        .init(name: "pstsdk-submessage.pst", format: .unicode, folders: 2, messages: 1, attachments: 1, embedded: 1),
        .init(name: "pstsdk-test_ansi.pst", format: .ansi, folders: 2, messages: 1, attachments: 0),
        .init(name: "pstsdk-test_unicode.pst", format: .unicode, folders: 2, messages: 1, attachments: 0),
        .init(name: "outlook-pst-rs-Empty.pst", format: .unicode, folders: 1, messages: 0, attachments: 0),
        .init(name: "go-pst-32-bit.pst", format: .ansi, folders: 2, messages: 1, attachments: 0),
        .init(name: "go-pst-support.pst", format: .unicode, folders: 21, messages: 17, attachments: 2, bytes: 3476),
        .init(name: "go-pst-enron.pst", format: .unicode, folders: 14, messages: 2178, attachments: 168, bytes: 11_229_972),
        .init(name: "java-libpst-dist-list.pst", format: .unicode, folders: 12, messages: 3, attachments: 2, embedded: 2),
        .init(name: "java-libpst-passworded.pst", format: .unicode, folders: 12, messages: 2, attachments: 0),
        .init(name: "pst-extractor-enron.pst", format: .unicode, folders: 7, messages: 71, attachments: 70,
              bytes: 11_837_529),
        .init(name: "java-libpst-example-2013.ost", format: .unicode4K, kind: .ost, folders: 25, messages: 3,
              attachments: 0),
        .init(name: "pst-extractor-mtnman1965.ost", format: .unicode4K, kind: .ost, folders: 39, messages: 214,
              attachments: 11, bytes: 151_342),
        .init(name: "pst-extractor-pstextractortest.ost", format: .unicode4K, kind: .ost, folders: 36, messages: 183,
              attachments: 34, bytes: 828_978),
    ]

    @Test(arguments: expected)
    func readsEverything(_ e: Expected) throws {
        let file = try PstFile(contentsOf: Samples.url(e.name))
        #expect(file.format == e.format)
        #expect(file.kind == e.kind)
        let tally = exhaust(file)
        #expect(tally.failures == 0)
        #expect(tally.folders == e.folders)
        #expect(tally.messages == e.messages)
        #expect(tally.attachments == e.attachments)
        #expect(tally.embedded == e.embedded)
        #expect(tally.attachmentBytes == e.bytes)
        // Every message in a folder is a message node of the file, and the node B-tree lists them all.
        #expect(try file.messageRevisions().count >= e.messages)
    }

    @Test func sampleMessageAndAttachment() throws {
        // pstsdk's sample1 (Unicode) and sample2 (ANSI) hold the same message.
        for name in ["pstsdk-sample1.pst", "pstsdk-sample2.pst"] {
            let file = try PstFile(contentsOf: Samples.url(name))
            let message = try file.message(PstNID(2_097_188))
            let email = try message.email()
            #expect(email.subject == "Here is a sample message")
            #expect(email.sender?.email == "terrymah@microsoft.com")
            #expect(email.sender?.addressType == "EX")
            #expect(email.categories.first == "Green Category" && email.categories.count == 2)
            #expect(email.messageID == "<B2FDDB8BE384C94794441DB4A7F3D8B804AE624B@TK5EX14MBXC114.redmond.corp.microsoft.com>")
            #expect(email.body?.hasPrefix("With a sample attachment.") == true)
            let attachment = message.attachments[0]
            #expect(attachment.fileName == "leah_thumper.jpg")
            let data = try attachment.data()
            #expect(data.count == 93142)
            #expect(data.prefix(3) == Data([0xFF, 0xD8, 0xFF]))
            #expect(Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    == "5c813cfb972fce84442a9d659f6f9ca336ea129e")
        }
    }

    @Test func embeddedMessage() throws {
        let file = try PstFile(contentsOf: Samples.url("pstsdk-submessage.pst"))
        let email = try file.message(PstNID(2_097_188)).email()
        #expect(email.subject == "This is a message which has an embedded message attached")
        let inner = try #require(email.attachments.first?.message)
        #expect(inner.subject == "This is an embedded message")
        #expect(inner.body?.hasPrefix("This is the body of an embedded message") == true)
        #expect(inner.recipients.first?.address.email == "terrymah@microsoft.com")
        // Its body is also kept as compressed RTF, which MsgKit decompresses and turns into HTML.
        #expect(inner.rtf?.count == 2496)
        #expect(inner.htmlBody?.contains("This is the body of an embedded message") == true)
        let byPath = try file.message(path: "2097188/0")
        #expect(byPath.subject == "This is an embedded message")
    }

    @Test func enronFolderTree() throws {
        // As pst-extractor's own tests describe the same file.
        let file = try PstFile(contentsOf: Samples.url("pst-extractor-enron.pst"))
        #expect(file.displayName == "Personal folders")
        #expect(file.encoding == .permute)
        #expect(try file.ipmSubtree().name == "Top of Personal Folders")
        #expect(try file.rootFolder().subfolders().count == 3)
        let paths = try file.folderTree().map { $0.path.joined(separator: "/") }
        #expect(paths == ["Deleted Items", "lokay-m", "lokay-m/MLOKAY (Non-Privileged)",
                          "lokay-m/MLOKAY (Non-Privileged)/TW-Commercial Group",
                          "lokay-m/MLOKAY (Non-Privileged)/Systems", "lokay-m/MLOKAY (Non-Privileged)/Sent Items",
                          "lokay-m/MLOKAY (Non-Privileged)/Personal"])
        let mlokay = try file.folderTree()[2].folder
        #expect(mlokay.contentCount == 1 && mlokay.unreadCount == 0)
    }

    @Test func outlook2013OST() throws {
        // java-libpst's Version36Test: the Inbox (node 8578) holds two messages, and message 2097284's body.
        let file = try PstFile(contentsOf: Samples.url("java-libpst-example-2013.ost"))
        #expect(file.version == 36)
        let inbox = try file.folder(PstNID(8578))
        #expect(inbox.contentCount == 2)
        #expect(try inbox.messageIDs().count == 2)
        let email = try file.message(PstNID(2_097_284)).email()
        let text = "This is an e-mail message sent automatically by Microsoft Outlook while testing the settings for your account."
        #expect(email.textBody?.trimmingCharacters(in: .whitespacesAndNewlines) == text
                || email.htmlBody?.contains(text) == true)
    }

    @Test func outlookComOSTAttachments() throws {
        // pst-extractor's PSTAttachment tests: OBA_2760.doc in the Inbox (PR_ATTACH_SIZE 54044), rickroll.jpg on a
        // task (4796 bytes, PR_ATTACH_SIZE 8447) and ContactPicture.jpg on a contact (PR_ATTACH_SIZE 14055).
        let file = try PstFile(contentsOf: Samples.url("pst-extractor-mtnman1965.ost"))
        var found: [String: (recorded: Int?, size: Int?)] = [:]
        for (_, folder) in try file.folderTree() {
            for (_, result) in try folder.messages() {
                for attachment in try result.get().attachments {
                    if let name = attachment.fileName { found[name] = (attachment.recordedSize, try attachment.dataSize()) }
                }
            }
        }
        #expect(found["OBA_2760.doc"]?.recorded == 54044)
        #expect(found["rickroll.jpg"]?.recorded == 8447)
        #expect(found["rickroll.jpg"]?.size == 4796)
        #expect(found["ContactPicture.jpg"]?.recorded == 14055)
    }

    @Test func distributionList() throws {
        // java-libpst's DistListTest names the list node 2097188 in the Contacts folder.
        let file = try PstFile(contentsOf: Samples.url("java-libpst-dist-list.pst"))
        let email = try file.message(PstNID(2_097_188)).email()
        #expect(email.messageClass == "IPM.DistList")
        #expect(email.subject == "test dist list")
    }

    @Test func rangedReadingGivesTheSame() throws {
        let url = Samples.url("go-pst-support.pst")
        let mapped = exhaust(try PstFile(contentsOf: url, access: .mapped), keepSubjects: true)
        let ranged = exhaust(try PstFile(contentsOf: url, access: .ranged), keepSubjects: true)
        #expect(mapped == ranged)
        #expect(mapped.subjects.count == 17)
    }

    /// The samples all use no encoding or compressible encoding. High encryption is tested by re-encoding one: every
    /// external block decoded and encoded with the cyclic method under its own id, and the header's method changed.
    @Test(arguments: ["pstsdk-sample2.pst", "go-pst-support.pst"])
    func highEncryption(_ name: String) throws {
        let original = try PstFile(contentsOf: Samples.url(name))
        var bytes = [UInt8](try Samples.bytes(name))
        let ndb = original.ndb
        try ndb.allBlocks { entry in
            guard !NDB.isInternal(entry.bid), entry.size > 0 else { return true }
            var data = Array(bytes[entry.offset..<entry.offset + entry.size])
            Crypt.decodePermute(&data)
            Crypt.encodeCyclic(&data, key: UInt32(truncatingIfNeeded: entry.bid & ~1))
            bytes.replaceSubrange(entry.offset..<entry.offset + entry.size, with: data)
            return true
        }
        bytes[ndb.format == .ansi ? 461 : 513] = 2
        let cyclic = try PstFile(data: Data(bytes))
        #expect(cyclic.encoding == .cyclic)
        #expect(exhaust(cyclic, keepSubjects: true) == exhaust(original, keepSubjects: true))
    }
}
