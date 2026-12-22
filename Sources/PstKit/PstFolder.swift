import Foundation

/// A folder: its name and counts, and the ids of its subfolders and messages, each read when asked for.
public struct PstFolder: Sendable {
    let file: PstFile
    public let nid: PstNID
    /// The folder above, nil for the root.
    public let parent: PstNID?
    public let name: String
    /// The number of messages, as the folder records it.
    public let contentCount: Int?
    public let unreadCount: Int?
    public let hasSubfolders: Bool
    /// What the folder holds: "IPF.Note" for mail, "IPF.Appointment", "IPF.Contact", "IPF.Task"...; nil for most mail
    /// folders in older files.
    public let containerClass: String?

    init(file: PstFile, nid: PstNID, parent: PstNID?, properties: PropertySet) {
        self.file = file
        self.nid = nid
        self.parent = parent
        name = properties.string(PropID.displayName) ?? ""
        contentCount = properties.int(PropID.contentCount)
        unreadCount = properties.int(PropID.contentUnreadCount)
        hasSubfolders = properties.bool(PropID.subfolders) ?? false
        containerClass = properties.string(PropID.containerClass)
    }

    /// The ids of the folder's subfolders, from its hierarchy table.
    public func subfolderIDs() throws -> [PstNID] {
        try rowIDs(of: nid.with(type: 0x0D)).filter(\.isFolder)
    }

    public func subfolders() throws -> [PstFolder] {
        try subfolderIDs().compactMap { try? file.folder($0) }
    }

    /// The ids of the folder's messages, in the order its contents table keeps them. Only the table's index is read,
    /// not the messages. Hidden items (the folder's rules and views) are listed with `hidden: true`.
    public func messageIDs(hidden: Bool = false) throws -> [PstNID] {
        let table = nid.with(type: hidden ? 0x0F : 0x0E)
        guard try file.ndb.node(table.rawValue) != nil else { return [] }
        return try rowIDs(of: table)
    }

    /// The folder's messages, each read as the sequence reaches it: a message that can't be read comes as a failure,
    /// with its id, and the rest still follow.
    public func messages(hidden: Bool = false) throws -> PstMessages {
        PstMessages(file: file, ids: try messageIDs(hidden: hidden))
    }

    private func rowIDs(of table: PstNID) throws -> [PstNID] {
        guard let entry = try file.ndb.node(table.rawValue) else { return [] }
        let node = try LTPNode.open(file.ndb, bidData: entry.bidData, bidSub: entry.bidSub)
        return try node.table().rows.map { PstNID($0.id) }
    }
}

/// A folder's messages, read one at a time as they're iterated.
public struct PstMessages: Sequence, Sendable {
    let file: PstFile
    public let ids: [PstNID]

    public struct Iterator: IteratorProtocol {
        let file: PstFile
        var remaining: ArraySlice<PstNID>

        public mutating func next() -> (nid: PstNID, result: Result<PstMessage, Error>)? {
            guard let nid = remaining.popFirst() else { return nil }
            return (nid, Result { try file.message(nid) })
        }
    }

    public func makeIterator() -> Iterator { Iterator(file: file, remaining: ids[...]) }
}
