import Foundation
import MsgKit
@testable import PstKit
import Testing

/// The hand-built mailbox, in each format and encoding, read back through every layer.
@Suite struct SyntheticTests {
    static let variants: [(PstFormat, PstEncoding)] = [
        (.unicode, .none), (.unicode, .permute), (.unicode, .cyclic),
        (.ansi, .none), (.ansi, .permute), (.ansi, .cyclic),
    ]

    @Test(arguments: 0..<6)
    func readsTheMailbox(_ variant: Int) throws {
        let (format, encoding) = Self.variants[variant]
        let file = try PstFile(data: Data(Fixture.mailbox(format: format, encoding: encoding)))
        #expect(file.format == format)
        #expect(file.encoding == encoding)
        #expect(file.kind == .pst)
        #expect(file.displayName == "Synthetic store")

        let top = try file.ipmSubtree()
        #expect(top.name == "Top of Personal Folders")
        let tree = try file.folderTree()
        #expect(tree.map(\.path) == [["Inbox"]])
        let inbox = tree[0].folder
        #expect(inbox.contentCount == 1)
        #expect(inbox.parent == top.nid)
        #expect(try inbox.messageIDs() == [PstNID(Fixture.messageNID)])

        let message = try file.message(PstNID(Fixture.messageNID))
        #expect(message.folder == inbox.nid)
        #expect(message.subject == "Quarterly figures")
        #expect(message.messageClass == "IPM.Note")
        #expect(message.conversationIndex == Data(repeating: 0xAB, count: 22))
        #expect(message.warnings.isEmpty)

        let email = try message.email()
        #expect(email.subject == "Quarterly figures")
        #expect(email.sender?.email == "ada@example.com")
        #expect(email.sender?.name == "Ada Lovelace")
        #expect(email.recipients.map(\.kind) == [.to, .cc])
        #expect(email.recipients.map(\.address.email) == ["charles@example.com", "mary@example.com"])
        #expect(email.sentDate == Fixture.sent)
        #expect(email.receivedDate == Fixture.sent.addingTimeInterval(60))
        #expect(email.messageID == "<figures@example.com>")
        #expect(email.inReplyTo == "<request@example.com>")
        #expect(email.body == "Please find the figures attached.")
        #expect(email.html?.hasPrefix("<p>A long HTML body.</p>") == true)
        #expect(email.html?.count == 24 * 200)
        #expect(email.displayTo == "Charles Babbage")
        #expect(email.categories == ["Finance", "Follow up"])

        // Attachments: names and sizes without the bytes, then the bytes streamed and whole.
        #expect(email.attachments.count == 2)
        #expect(email.attachments[0].fileName == "numbers.bin")
        #expect(email.attachments[0].data == nil)
        #expect(email.attachments[1].message?.subject == "Inner message")
        #expect(email.attachments[1].message?.body == "The attached message's body.")

        let file1 = message.attachments[0]
        #expect(file1.hasData && !file1.isMessage)
        #expect(file1.mimeType == "application/octet-stream")
        #expect(try file1.dataSize() == Fixture.attachmentBytes.count)
        var chunks = 0
        var streamed = Data()
        try file1.stream { chunks += 1; streamed.append($0) }
        #expect(chunks == 3)
        #expect(streamed == Data(Fixture.attachmentBytes))
        #expect(throws: PstError.self) { try file1.data(limit: 10_000) }

        let loaded = try message.email(attachments: .withData)
        #expect(loaded.attachments[0].data == Data(Fixture.attachmentBytes))

        let inner = try file.message(path: "\(Fixture.messageNID)/1")
        #expect(inner.subject == "Inner message")
        #expect(inner.folder == nil && inner.revision == nil)
        #expect(throws: PstError.self) { try file.message(path: "\(Fixture.messageNID)/0") }

        let revisions = try file.messageRevisions()
        #expect(revisions.map(\.nid) == [PstNID(Fixture.messageNID)])
        #expect(revisions[0].revision == message.revision)
    }

    @Test(arguments: [PstFormat.unicode, .ansi])
    func twoLevelDataAndSubnodes(_ format: PstFormat) throws {
        // Neither an XXBLOCK nor an SIBLOCK is in any public sample, so both are built small here.
        var b = PstBuilder(format: format, encoding: .permute)
        let data = (0..<10_000).map { UInt8(truncatingIfNeeded: $0 * 3) }
        let tree = b.addTwoLevelData(data, perBlock: 700, perArray: 4)
        let subs = (0..<9).map { SubnodeEntry(nid: UInt32(0x1F + $0 * 0x20), bidData: b.addData([UInt8($0)]), bidSub: 0) }
        let list = b.addTwoLevelSubnodes(subs, perList: 4)
        b.addNode(0x20_0024, data: tree, sub: list)
        let file = try PstFile(data: Data(b.build()))
        let node = try file.ndb.findNode(0x20_0024)
        let read = try file.ndb.dataTree(node.bidData)
        #expect(read.blocks.count == 15 && read.size == 10_000)
        #expect(try file.ndb.data(node.bidData, limit: 1 << 20) == data)
        #expect(throws: PstError.tooLarge(10_000)) { try file.ndb.data(node.bidData, limit: 5000) }
        let subnodes = try file.ndb.subnodes(node.bidSub)
        #expect(subnodes.count == 9)
        #expect(try file.ndb.data(subnodes[0x1F + 8 * 0x20]!.bidData, limit: 10) == [8])
    }

    @Test func rangedAndMappedReadingAgree() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pstkit-\(UUID().uuidString).pst")
        try Data(Fixture.mailbox()).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        for access in [PstFile.Access.mapped, .ranged, .automatic] {
            let file = try PstFile(contentsOf: url, access: access)
            let email = try file.message(PstNID(Fixture.messageNID)).email(attachments: .withData)
            #expect(email.attachments[0].data == Data(Fixture.attachmentBytes))
        }
    }

    @Test func mailboxReaderGivesFolderPathsAndIDs() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pstkit-\(UUID().uuidString).pst")
        try Data(Fixture.mailbox()).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        var seen: [String] = []
        try MailboxReader.visit(url) { seen.append($0.location + " " + $0.message.subject) }
        #expect(seen == ["Inbox/\(Fixture.messageNID) Quarterly figures"])
    }

    @Test func nodeIDs() {
        #expect(PstNID("2097188") == PstNID(0x20_0024))
        #expect(PstNID("0x200024") == PstNID(0x20_0024))
        #expect(PstNID("inbox") == nil)
        #expect(PstNID(0x20_0024).isMessage && PstNID(0x8042).isFolder)
        #expect(PstNID(0x8042).with(type: 0x0E).rawValue == 0x804E)
    }

    @Test func heapItemsAndTheirBounds() throws {
        var heap = HeapBuilder(0xBC)
        let a = heap.add([1, 2, 3])
        let b = heap.add([])
        let c = heap.add(Array(repeating: 9, count: 100))
        heap.userRoot = a
        let parsed = try Heap(blocks: [heap.bytes()], format: .unicode)
        #expect(parsed.clientSignature == 0xBC && parsed.userRoot == a)
        #expect(try parsed.item(a) == [1, 2, 3])
        #expect(try parsed.item(b) == [])
        #expect(try parsed.item(c).count == 100)
        #expect(try parsed.item(0) == [])
        #expect(throws: PstError.self) { try parsed.item(4 << 5) }            // past the last item
        #expect(throws: PstError.self) { try parsed.item(1 << 5 | 1 << 16) }  // a block the heap hasn't
        #expect(throws: PstError.self) { try parsed.item(0x21) }              // a node id, not a heap id
        #expect(throws: PstError.self) { try Heap(blocks: [[0, 0, 0xEB, 0xBC, 0, 0, 0, 0, 0, 0, 0, 0]], format: .unicode) }
    }

    @Test func fourKilobytePageHeapIDs() throws {
        // With 4 KB pages a HID gives its index 14 bits and its block 13: item 1 of block 1 is 1 << 5 | 1 << 19.
        var heap = HeapBuilder(0xBC)
        _ = heap.add([7])
        let block = heap.bytes()
        let parsed = try Heap(blocks: [block, block], format: .unicode4K)
        #expect(try parsed.item(1 << 5 | 1 << 19) == [7])
        #expect(throws: PstError.self) { try parsed.item(1 << 5 | 2 << 19) }
    }

    @Test func deflatedBlocks() throws {
        // OST 2013 deflates blocks; data that inflates to any other size than the trailer's is refused.
        let plain = [UInt8](repeating: 0x41, count: 5000) + Array("end".utf8)
        let raw = try (NSData(data: Data(plain)).compressed(using: .zlib) as Data)
        #expect(try NDB.inflate([UInt8](raw), size: plain.count) == plain)
        #expect(throws: PstError.self) { try NDB.inflate([UInt8](raw), size: plain.count - 1) }
        #expect(throws: PstError.self) { try NDB.inflate([UInt8](raw), size: plain.count + 1) }
        #expect(throws: PstError.self) { try NDB.inflate([1, 2, 3], size: 10) }
        // Wrapped as zlib (RFC 1950), its checksum is checked too.
        var wrapped: [UInt8] = [0x78, 0x9C] + [UInt8](raw)
        let adler = NDB.adler32(plain)
        wrapped += [UInt8(adler >> 24), UInt8(adler >> 16 & 0xFF), UInt8(adler >> 8 & 0xFF), UInt8(adler & 0xFF)]
        #expect(try NDB.inflate(wrapped, size: plain.count) == plain)
        wrapped[wrapped.count - 1] ^= 1
        #expect(throws: PstError.unsupportedCompression("deflated data whose checksum disagrees")) {
            try NDB.inflate(wrapped, size: plain.count)
        }
    }
}
