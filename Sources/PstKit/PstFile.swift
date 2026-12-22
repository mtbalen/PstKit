import Foundation
import MsgKit

/// A node id: the stable name of a folder or message within one file. It survives the message being read, moved
/// within its folder or marked read, so it's what a citation or an index entry keeps to find the message again.
public struct PstNID: RawRepresentable, Hashable, Comparable, Sendable, CustomStringConvertible {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public init(_ rawValue: UInt32) { self.rawValue = rawValue }

    /// From its decimal form ("2097252") or hexadecimal ("0x200064").
    public init?(_ text: String) {
        let lower = text.lowercased()
        if lower.hasPrefix("0x"), let value = UInt32(lower.dropFirst(2), radix: 16) {
            rawValue = value
        } else if let value = UInt32(text) {
            rawValue = value
        } else {
            return nil
        }
    }

    /// The node's type (MS-PST 2.2.2.1): 2 a folder, 4 a message, 5 an attachment, 8 a folder's hidden item.
    public var type: Int { Int(rawValue & 0x1F) }
    public var isFolder: Bool { type == 2 || type == 3 }
    public var isMessage: Bool { type == 4 || type == 8 }

    /// Decimal, as libpff and readpst print node ids.
    public var description: String { String(rawValue) }

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    static let messageStore = PstNID(0x21)
    static let rootFolder = PstNID(0x122)

    /// The same node index with another type: a folder's hierarchy (0x0D), contents (0x0E) or hidden contents (0x0F)
    /// table.
    func with(type: UInt32) -> PstNID { PstNID(rawValue & ~0x1F | type) }
}

/// An Outlook data file: a `.pst`, or an `.ost` (an offline copy of an Exchange mailbox), opened for reading.
///
/// Opening reads the header and the map of named properties, nothing more; folders and messages are read as they're
/// asked for. The file is mapped or read a range at a time, never loaded whole. Every type is `Sendable`, and reading is
/// safe from many threads at once.
public final class PstFile: Sendable {
    public enum Access: Sendable {
        /// Mapped for a file on a local disk, read range by range otherwise (a network volume, a file in iCloud Drive,
        /// a removable disk), where a mapped page that can't be read would crash the process.
        case automatic
        case mapped
        case ranged
    }

    /// The largest single property value read into memory: a body, an attachment loaded whole.
    public static let defaultValueLimit = 512 << 20
    /// The largest heap (a property or table context's structure, not its large values) PstKit will build.
    static let defaultHeapLimit = 64 << 20
    /// Attached items within attached items are read this deep, as MsgKit does.
    public static let maxDepth = 10

    let ndb: NDB
    let names: NameMap
    public let url: URL?

    public var format: PstFormat { ndb.header.format }
    public var kind: PstKind { ndb.header.kind }
    public var encoding: PstEncoding { ndb.header.encoding }
    /// The file's NDB version: 14 or 15 ANSI, 23 Unicode, 36 Unicode with 4 KB pages.
    public var version: Int { ndb.header.version }
    public var fileSize: Int { ndb.source.size }
    /// The store's name, as Outlook shows it at the top of the folder list ("Personal Folders", an account's address).
    public let displayName: String?

    public convenience init(contentsOf url: URL, access: Access = .automatic) throws {
        let source: ByteSource
        switch access {
        case .mapped:
            source = MappedSource(try Data(contentsOf: url, options: .alwaysMapped))
        case .ranged:
            source = try RangedSource(url)
        case .automatic:
            source = PstFile.isSafeToMap(url) ? MappedSource(try Data(contentsOf: url, options: .alwaysMapped))
                : try RangedSource(url)
        }
        try self.init(source: source, url: url)
    }

    /// A file already in memory (or mapped by the caller).
    public convenience init(data: Data) throws {
        try self.init(source: MappedSource(data), url: nil)
    }

    init(source: ByteSource, url: URL?) throws {
        self.url = url
        ndb = try NDB(source: source)
        // A damaged name map costs the named properties, not the file.
        names = (try? NameMap(ndb)) ?? NameMap()
        displayName = try? PstFile.storeName(ndb)
    }

    /// Whether mapping the file is safe: a regular file on a local, internal volume, not one of iCloud's.
    static func isSafeToMap(_ url: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeIsInternalKey, .isUbiquitousItemKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return false }
        return values.volumeIsLocal == true && values.volumeIsInternal == true && values.isUbiquitousItem != true
    }

    private static func storeName(_ ndb: NDB) throws -> String? {
        guard let entry = try ndb.node(PstNID.messageStore.rawValue) else { return nil }
        let properties = try LTPNode.open(ndb, bidData: entry.bidData, bidSub: entry.bidSub).properties()
        return properties.string(PropID.displayName)
    }

    // MARK: Folders

    /// The root of the folder tree, above the folders Outlook shows (they're under `ipmSubtree()`).
    public func rootFolder() throws -> PstFolder { try folder(PstNID.rootFolder) }

    /// The folder Outlook shows as the top of the store, holding the Inbox and the rest: named by the message store's
    /// PR_IPM_SUBTREE_ENTRYID, else the root's first subfolder that has subfolders of its own.
    public func ipmSubtree() throws -> PstFolder {
        if let entry = try ndb.node(PstNID.messageStore.rawValue),
           let properties = try? LTPNode.open(ndb, bidData: entry.bidData, bidSub: entry.bidSub).properties(),
           let id = try? properties.bytes(PropID.ipmSubtreeEntryID), id.count >= 24,
           let nid = try? id.u32(20), let folder = try? folder(PstNID(nid)) {
            return folder
        }
        // An OST's store names no subtree. Its root holds "Root - Mailbox" (and often "Root - Public"), each with an
        // IPM_SUBTREE: the mailbox's is the one Outlook shows.
        let root = try rootFolder()
        let tops = try root.subfolders()
        var candidates: [(top: PstFolder, subtree: PstFolder)] = []
        for top in tops {
            if let subtree = (try? top.subfolders())?.first(where: { $0.name.uppercased() == "IPM_SUBTREE" }) {
                candidates.append((top, subtree))
            }
        }
        if let mailbox = candidates.first(where: { !$0.top.name.lowercased().contains("public") }) ?? candidates.first {
            return mailbox.subtree
        }
        return tops.first { $0.hasSubfolders } ?? root
    }

    public func folder(_ nid: PstNID) throws -> PstFolder {
        let entry = try ndb.findNode(nid.rawValue)
        guard nid.isFolder else { throw PstError.notFound("folder \(nid) (node \(nid) is not a folder)") }
        let properties = try LTPNode.open(ndb, bidData: entry.bidData, bidSub: entry.bidSub).properties()
        return PstFolder(file: self, nid: nid, parent: entry.parent == nid.rawValue ? nil : PstNID(entry.parent),
                         properties: properties)
    }

    /// Every folder below `top` (by default the IPM subtree), depth first, each with its path of names from `top`.
    /// Search folders are left out, as their messages are in other folders. A folder that can't be read is reported to
    /// `failed` and its subtree skipped.
    public func folderTree(from top: PstFolder? = nil,
                           failed: (PstNID, Error) -> Void = { _, _ in }) throws -> [(path: [String], folder: PstFolder)] {
        let start = try top ?? ipmSubtree()
        var out: [(path: [String], folder: PstFolder)] = []
        var seen: Set<PstNID> = [start.nid]
        func visit(_ folder: PstFolder, path: [String], depth: Int) {
            guard depth < 64 else { return }
            let children: [PstNID]
            do { children = try folder.subfolderIDs() } catch { failed(folder.nid, error); return }
            // Search folders (node type 3) list messages kept in other folders: walking them would give each twice.
            for nid in children where nid.type == 2 && seen.insert(nid).inserted {
                do {
                    let child = try self.folder(nid)
                    let childPath = path + [child.name]
                    out.append((childPath, child))
                    visit(child, path: childPath, depth: depth + 1)
                } catch {
                    failed(nid, error)
                }
            }
        }
        visit(start, path: [], depth: 0)
        return out
    }

    // MARK: Messages

    /// The message with this node id, its properties, recipients' and attachments' list read (attachments' bytes
    /// left in the file).
    public func message(_ nid: PstNID) throws -> PstMessage {
        let entry = try ndb.findNode(nid.rawValue)
        let node = try LTPNode.open(ndb, bidData: entry.bidData, bidSub: entry.bidSub)
        return try PstMessage(file: self, nid: nid, folder: PstNID(entry.parent), node: node, depth: 0,
                              revision: String(format: "%llx.%llx", entry.bidData, entry.bidSub))
    }

    /// A message, or an item attached to one, by its path: the message's id, then each attachment's index
    /// ("2097252", "2097252/0", "2097252/1/0").
    public func message(path: String) throws -> PstMessage {
        let parts = path.split(separator: "/").map(String.init)
        guard let first = parts.first, let nid = PstNID(first) else { throw PstError.notFound("message \(path)") }
        var message = try self.message(nid)
        for part in parts.dropFirst() {
            guard let index = Int(part), message.attachments.indices.contains(index) else {
                throw PstError.notFound("attachment \(part) of \(path)")
            }
            message = try message.attachments[index].embeddedMessage()
        }
        return message
    }

    /// Every message node in the file, with its folder and revision, read from the node B-tree alone: no message is
    /// opened, so a file of 100,000 messages is listed in a fraction of a second. A message whose revision differs
    /// from the one stored last time has changed (Outlook writes changed data to new blocks, so the ids of a
    /// message's data and subnodes change with it). Hidden messages (rules, views, settings) are left out unless
    /// asked for.
    public func messageRevisions(includeHidden: Bool = false) throws -> [PstMessageRevision] {
        var out: [PstMessageRevision] = []
        try ndb.allNodes { entry in
            let nid = PstNID(entry.nid)
            if nid.type == 4 || (includeHidden && nid.type == 8) {
                out.append(PstMessageRevision(nid: nid, folder: PstNID(entry.parent),
                                              revision: String(format: "%llx.%llx", entry.bidData, entry.bidSub)))
            }
            return true
        }
        return out
    }
}

/// A message's place and revision, as the node B-tree gives them.
public struct PstMessageRevision: Sendable, Hashable {
    public let nid: PstNID
    public let folder: PstNID
    /// Changes whenever the message's data does.
    public let revision: String
}

/// MAPI property ids PstKit reads itself (MS-OXPROPS).
enum PropID {
    static let messageClass: UInt16 = 0x001A, subject: UInt16 = 0x0037, conversationIndex: UInt16 = 0x0071,
               displayName: UInt16 = 0x3001, attachSize: UInt16 = 0x0E20, attachData: UInt16 = 0x3701,
               attachFilename: UInt16 = 0x3704, attachMethod: UInt16 = 0x3705, attachLongFilename: UInt16 = 0x3707,
               attachMimeTag: UInt16 = 0x370E, attachContentID: UInt16 = 0x3712, attachFlags: UInt16 = 0x3714,
               attachmentHidden: UInt16 = 0x7FFE, messageCodepage: UInt16 = 0x3FFD,
               contentCount: UInt16 = 0x3602, contentUnreadCount: UInt16 = 0x3603, subfolders: UInt16 = 0x360A,
               containerClass: UInt16 = 0x3613, ipmSubtreeEntryID: UInt16 = 0x35E0,
               lastModificationTime: UInt16 = 0x3008, deliveryTime: UInt16 = 0x0E06, submitTime: UInt16 = 0x0039,
               ltpRowID: UInt16 = 0x67F2, rtfCompressed: UInt16 = 0x1009, ltpRowVersion: UInt16 = 0x67F3, messageSize: UInt16 = 0x0E08

    /// The subnodes every message keeps its recipient and attachment tables in.
    static let recipientTable: UInt32 = 0x692, attachmentTable: UInt32 = 0x671
}
