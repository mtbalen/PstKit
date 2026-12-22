import Foundation

/// How a file is laid out: its NDB version decides the size of every id, entry, page and block trailer.
public enum PstFormat: String, Sendable, CustomStringConvertible {
    /// Outlook 97–2002: 32-bit ids and offsets, at most 2 GB, 8-bit strings in a codepage.
    case ansi
    /// Outlook 2003 on: 64-bit ids and offsets, Unicode strings, 512-byte pages.
    case unicode
    /// Outlook 2013's OST: as Unicode, but with 4 KB pages, blocks up to 64 KB and deflated data blocks.
    case unicode4K

    public var description: String {
        switch self {
        case .ansi: "ANSI (32-bit)"
        case .unicode: "Unicode (64-bit)"
        case .unicode4K: "Unicode with 4 KB pages"
        }
    }

    var isAnsi: Bool { self == .ansi }
    var pageSize: Int { self == .unicode4K ? 4096 : 512 }
    /// Blocks start on multiples of this.
    var blockAlignment: Int { self == .unicode4K ? 512 : 64 }
    var blockTrailerSize: Int {
        switch self {
        case .ansi: 12
        case .unicode: 16
        case .unicode4K: 24
        }
    }
    /// The size of a block id, node id field, or file offset as stored.
    var idSize: Int { isAnsi ? 4 : 8 }
}

/// Whether the file is a personal store or an offline copy of an Exchange mailbox. Their formats are the same; an OST
/// tends to hold fewer of the properties a PST copies in (a sender's SMTP address, say), as Exchange keeps them.
public enum PstKind: String, Sendable {
    case pst, ost
}

/// How the file's data blocks are encoded (bCryptMethod).
public enum PstEncoding: String, Sendable {
    case none
    /// "Compressible encryption" (NDB_CRYPT_PERMUTE): a byte substitution.
    case permute
    /// "High encryption" (NDB_CRYPT_CYCLIC): three substitutions keyed by block id. Undone like the other; Outlook's
    /// name for it promises more than it gives.
    case cyclic
}

/// A reference to a page or block: its id and where it is.
struct BlockRef: Sendable, Hashable {
    var bid: UInt64
    var offset: Int
}

/// The file header (MS-PST 2.2.2.6), the parts PstKit uses.
struct Header: Sendable {
    var format: PstFormat
    var kind: PstKind
    var encoding: PstEncoding
    var version: Int
    var fileSize: Int
    var nbtRoot: BlockRef
    var bbtRoot: BlockRef

    static let magic: [UInt8] = [0x21, 0x42, 0x44, 0x4E]   // "!BDN"

    init(_ bytes: [UInt8]) throws {
        guard bytes.count >= 4, Array(bytes[0..<4]) == Header.magic else { throw PstError.notOutlookFile }
        // The ANSI header's fields end at 462, the Unicode one's at 516.
        guard bytes.count >= 516 else { throw PstError.truncated }
        let client = try bytes.u16(8)
        switch client {
        case 0x4D53: kind = .pst          // "SM"
        case 0x4F53: kind = .ost          // "SO"
        case 0x4241: kind = .pst          // "AB", a personal address book: same structures
        default: throw PstError.notOutlookFile
        }
        version = Int(try bytes.u16(10))
        let crypt: UInt8
        switch version {
        case 14, 15:
            format = .ansi
            fileSize = Int(try bytes.u32(168))
            nbtRoot = BlockRef(bid: UInt64(try bytes.u32(184)), offset: Int(try bytes.u32(188)))
            bbtRoot = BlockRef(bid: UInt64(try bytes.u32(192)), offset: Int(try bytes.u32(196)))
            crypt = try bytes.u8(461)
        case 21, 23, 36, 37:
            format = version >= 36 ? .unicode4K : .unicode
            fileSize = try checkedInt(try bytes.u64(184))
            nbtRoot = BlockRef(bid: try bytes.u64(216), offset: try checkedInt(try bytes.u64(224)))
            bbtRoot = BlockRef(bid: try bytes.u64(232), offset: try checkedInt(try bytes.u64(240)))
            crypt = try bytes.u8(513)
        default:
            throw PstError.unsupportedVersion(version)
        }
        switch crypt {
        case 0: encoding = .none
        case 1: encoding = .permute
        case 2: encoding = .cyclic
        case 0x10: throw PstError.encrypted("protected with Windows Information Protection, which needs the user's key")
        default: throw PstError.encrypted("an unknown method (\(crypt))")
        }
    }
}
