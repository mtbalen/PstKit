import Foundation
import MsgKit

/// How a message's attachments come back in its `MsgMessage`.
public enum PstAttachmentLoading: Sendable {
    /// Names, types and sizes only; the bytes stay in the file, read with `PstAttachment.stream` or `data()` when
    /// wanted. Attached Outlook items still come back as messages, as they're the message's text.
    case metadata
    /// Every attachment's bytes with the message, as `MsgAttachment.Content.file`.
    case withData
}

/// A message (or any Outlook item: a meeting, a contact, a task) in a PST, or an item attached to one.
///
/// Opening one reads its properties and the list of its recipients and attachments; bodies are read when `email()`
/// asks for them, attachments' bytes only when asked for themselves.
public struct PstMessage: Sendable {
    let file: PstFile
    let node: LTPNode
    let properties: PropertySet
    let depth: Int

    /// The message's node id; for an attached item, the id of its subnode within its attachment.
    public let nid: PstNID
    /// The folder it's in; nil for an attached item.
    public let folder: PstNID?
    /// Changes whenever the message's data does (see `PstFile.messageRevisions`); nil for an attached item.
    public let revision: String?
    public let attachments: [PstAttachment]
    /// What couldn't be read without stopping the rest: a damaged recipient table, an attachment that wouldn't open.
    public private(set) var warnings: [String] = []

    init(file: PstFile, nid: PstNID, folder: PstNID?, node: LTPNode, depth: Int, revision: String?) throws {
        self.file = file
        self.nid = nid
        self.folder = folder
        self.node = node
        self.depth = depth
        self.revision = revision
        properties = try node.properties()

        var attachments: [PstAttachment] = []
        var warnings: [String] = []
        if node.subnodes[PropID.attachmentTable] != nil {
            do {
                let table = try node.open(subnode: PropID.attachmentTable).table()
                for (index, row) in table.rows.enumerated() {
                    do {
                        let attachmentNode = try node.open(subnode: row.id)
                        attachments.append(try PstAttachment(file: file, index: index, nid: PstNID(row.id),
                                                             node: attachmentNode, depth: depth))
                    } catch {
                        warnings.append("attachment \(index): \(error)")
                    }
                }
            } catch {
                warnings.append("attachment table: \(error)")
            }
        }
        self.attachments = attachments
        self.warnings = warnings
    }

    var codepage: Int? { properties.int(PropID.messageCodepage) }

    /// The item's kind: "IPM.Note" for an email, "IPM.Appointment", "IPM.Contact"...
    public var messageClass: String? { properties.string(PropID.messageClass, codepage: codepage) }
    public var subject: String {
        var subject = properties.string(PropID.subject, codepage: codepage) ?? ""
        // A subject may start with a prefix marker (0x01 and its length) that isn't part of the text.
        if subject.unicodeScalars.first?.value == 1 { subject = String(subject.dropFirst(2)) }
        return subject
    }
    /// PR_CONVERSATION_INDEX: the thread a message belongs to (its first 22 bytes) and its place in it (5 bytes a reply).
    public var conversationIndex: Data? { (try? properties.bytes(PropID.conversationIndex)).map { Data($0) } }
    public var sentDate: Date? { properties.date(PropID.submitTime) }
    public var receivedDate: Date? { properties.date(PropID.deliveryTime) }
    public var modificationDate: Date? { properties.date(PropID.lastModificationTime) }
    /// PR_MESSAGE_SIZE: the message's size as Outlook counts it, attachments included.
    public var size: Int? { properties.int(PropID.messageSize) }

    /// The ids and types of every property the message has, for inspection.
    public var propertyTags: [(id: UInt16, type: UInt16)] {
        properties.values.map { ($0.key, $0.value.type) }.sorted { $0.id < $1.id }
    }

    /// A property's raw bytes, as MS-OXCDATA lays them out.
    public func rawProperty(_ id: UInt16) throws -> Data? { try properties.bytes(id).map { Data($0) } }

    /// The message as MsgKit's `MsgMessage`, the same as the message saved as a `.msg` would give: sender, recipients
    /// by type, dates, headers, plain, HTML and RTF bodies, named properties, and its attachments (their bytes too, with
    /// `.withData`), attached items as messages of their own.
    public func email(attachments loading: PstAttachmentLoading = .metadata) throws -> MsgMessage {
        var count = 0
        let stream = TnefWriter.stream(try tnef(loading, attachmentCount: &count), names: file.names)
        return try TnefReader.read(Data(stream))
    }

    /// The message's properties, recipients and attachments, ready to be written as TNEF.
    func tnef(_ loading: PstAttachmentLoading, attachmentCount: inout Int) throws -> TnefMessage {
        var message = TnefMessage()
        message.properties = resolved(properties)
        if node.subnodes[PropID.recipientTable] != nil, let table = try? node.open(subnode: PropID.recipientTable).table(),
           let rows = try? table.allRows() {
            message.recipients = rows.map { resolved($0.properties) }
        }
        for attachment in attachments {
            guard attachmentCount < TnefReader.maxAttachments else { break }
            attachmentCount += 1
            var properties = resolved(attachment.properties).filter { $0.id != PropID.attachData }
            var embedded: [UInt8]?
            if attachment.isMessage {
                if depth + 1 < PstFile.maxDepth, let inner = try? attachment.embeddedMessage() {
                    embedded = TnefWriter.stream(try inner.tnef(loading, attachmentCount: &attachmentCount),
                                                 names: file.names)
                }
            } else if loading == .withData, attachment.hasData {
                // An OLE object's bytes go as binary: MsgKit opens them as an OLE object by the attachment method.
                properties.append(.init(id: PropID.attachData, type: PropType.binary, bytes: [UInt8](try attachment.data())))
            }
            message.attachments.append(.init(properties: properties, embedded: embedded))
        }
        return message
    }

    /// Every property TNEF can carry, its value read. A value that can't be read is left out.
    private func resolved(_ set: PropertySet) -> [TnefMessage.Property] {
        var out: [TnefMessage.Property] = []
        for (id, value) in set.values.sorted(by: { $0.key < $1.key }) {
            guard TnefWriter.carries(value.type), id != PropID.ltpRowID, id != PropID.ltpRowVersion,
                  var bytes = try? set.bytes(id) else { continue }
            // A PST subject may start with 0x01 and a character giving the length of its prefix ("RE: "): a marker of
            // the store's, not part of the subject, and absent from the same message as a .msg.
            if id == PropID.subject {
                if value.type == PropType.unicode, bytes.count >= 4, bytes[0] == 1, bytes[1] == 0 {
                    bytes.removeFirst(4)
                } else if value.type == PropType.string8, bytes.count >= 2, bytes[0] == 1 {
                    bytes.removeFirst(2)
                }
            }
            out.append(.init(id: id, type: value.type, bytes: bytes))
        }
        return out
    }
}

/// An attachment: its name, type and size, with its bytes read only when asked for.
public struct PstAttachment: Sendable {
    let file: PstFile
    let node: LTPNode
    let properties: PropertySet
    let depth: Int

    /// Its place in the message's list of attachments, from 0.
    public let index: Int
    /// Its subnode's id within the message.
    public let nid: PstNID
    /// The file name, long form preferred, else the display name.
    public let fileName: String?
    public let displayName: String?
    public let mimeType: String?
    public let contentID: String?
    /// PR_ATTACH_METHOD: 1 by value, 2–4 by reference, 5 an Outlook item, 6 OLE.
    public let method: Int?
    /// PR_ATTACH_SIZE, as Outlook records it (the bytes plus a little for the attachment's properties).
    public let recordedSize: Int?
    /// Whether it's part of the body (an inline image) rather than an attachment the reader sees.
    public let isInline: Bool

    init(file: PstFile, index: Int, nid: PstNID, node: LTPNode, depth: Int) throws {
        self.file = file
        self.index = index
        self.nid = nid
        self.node = node
        self.depth = depth
        let p = try node.properties()
        properties = p
        let codepage = p.int(PropID.messageCodepage)
        func text(_ id: UInt16) -> String? {
            p.string(id, codepage: codepage).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        }
        displayName = text(PropID.displayName)
        fileName = text(PropID.attachLongFilename) ?? text(PropID.attachFilename) ?? displayName
        mimeType = text(PropID.attachMimeTag)
        var cid = text(PropID.attachContentID)
        if let id = cid, id.hasPrefix("<"), id.hasSuffix(">") { cid = String(id.dropFirst().dropLast()) }
        contentID = cid
        method = p.int(PropID.attachMethod)
        recordedSize = p.int(PropID.attachSize)
        isInline = p.bool(PropID.attachmentHidden) == true || (p.int(PropID.attachFlags) ?? 0) & 4 != 0
    }

    /// Whether it's an attached Outlook item (a forwarded email, a meeting), read with `embeddedMessage()`.
    public var isMessage: Bool { method == 5 && properties.type(PropID.attachData) == PropType.object }

    /// Whether it holds bytes to read: a file, or an OLE object's compound file.
    public var hasData: Bool {
        guard let type = properties.type(PropID.attachData) else { return false }
        return type == PropType.binary || (type == PropType.object && method != 5)
    }

    /// The node holding the data: a subnode's id, or nil when the bytes are a heap item (small ones).
    private func dataReference() throws -> UInt32? {
        guard let value = properties.values[PropID.attachData], case .reference(let hnid) = value.raw else { return nil }
        if value.type == PropType.object, hnid & 0x1F == 0 {
            // An object's value is its subnode id and size, kept as a heap item.
            let item = try node.read(hnid, limit: 64)
            return try item.u32(0)
        }
        return hnid
    }

    /// The attached item, read as a message of its own.
    public func embeddedMessage() throws -> PstMessage {
        guard isMessage, let nid = try dataReference() else { throw PstError.notFound("an attached item in attachment \(index)") }
        guard depth + 1 < PstFile.maxDepth else { throw PstError.corrupt("attached items nested too deep") }
        let inner = try node.open(subnode: nid)
        return try PstMessage(file: file, nid: PstNID(nid), folder: nil, node: inner, depth: depth + 1, revision: nil)
    }

    /// The attachment's size in bytes, from its data's own structure (no data read beyond an array block or two).
    public func dataSize() throws -> Int? {
        guard hasData, let hnid = try dataReference() else { return nil }
        if hnid & 0x1F == 0 { return try node.read(hnid, limit: 1 << 20).count }
        guard let sub = node.subnodes[hnid] else { return nil }
        let tree = try file.ndb.dataTree(sub.bidData)
        if tree.size >= 0 { return tree.size }
        return try file.ndb.block(tree.blocks[0]).count
    }

    /// The bytes, block by block (8 KB, or 64 KB in an OST with 4 KB pages), so an attachment of any size is copied
    /// out in constant memory.
    public func stream(_ body: (Data) throws -> Void) throws {
        guard hasData, let hnid = try dataReference() else { throw PstError.notFound("data of attachment \(index)") }
        if hnid & 0x1F == 0 {
            try body(Data(try node.read(hnid, limit: 1 << 20)))
            return
        }
        guard let sub = node.subnodes[hnid] else { throw PstError.notFound("data of attachment \(index)") }
        // No attachment is bigger than the file holds: a damaged array listing one block many times stops there.
        var total = 0
        for bid in try file.ndb.dataTree(sub.bidData).blocks {
            try Task.checkCancellation()
            let block = try file.ndb.block(bid)
            total += block.count
            guard total <= file.ndb.maxNodeData else { throw PstError.corrupt("an attachment larger than its file") }
            try body(Data(block))
        }
    }

    /// The bytes whole, refused past `limit`.
    public func data(limit: Int = PstFile.defaultValueLimit) throws -> Data {
        var out = Data()
        try stream { chunk in
            guard out.count + chunk.count <= limit else { throw PstError.tooLarge(out.count + chunk.count) }
            out.append(chunk)
        }
        return out
    }

    /// Writes the bytes to a file, streamed.
    public func write(to url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try stream { try handle.write(contentsOf: $0) }
    }
}
