import Foundation

/// The file's named properties (MS-PST 2.4.7): property ids from 0x8000 up, each standing for a property set's GUID and
/// a number or name. Outlook keeps its own fields (an appointment's start, a contact's addresses) this way, and the ids
/// differ from file to file, so they're resolved here once.
struct NameMap: Sendable {
    enum Name: Sendable, Hashable {
        case id(UInt32)
        /// The name, as the UTF-16 the file stores it in.
        case string([UInt8])
    }

    /// The 16 bytes of a GUID as stored, and the name within its set.
    var entries: [UInt16: (guid: [UInt8], name: Name)] = [:]

    /// PS_MAPI, {00020328-0000-0000-C000-000000000046}, as stored (little-endian fields).
    static let psMAPI: [UInt8] = [0x28, 0x03, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00,
                                  0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46]
    /// PS_PUBLIC_STRINGS, {00020329-0000-0000-C000-000000000046}.
    static let psPublicStrings: [UInt8] = [0x29, 0x03, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00,
                                           0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46]

    static let nid: UInt32 = 0x61

    init() {}

    /// The map in node 0x61. A file without one (some do) has no named properties to resolve.
    init(_ ndb: NDB) throws {
        guard let entry = try ndb.node(NameMap.nid) else { return }
        let node = try LTPNode.open(ndb, bidData: entry.bidData, bidSub: entry.bidSub)
        let properties = try node.properties()
        let guids = try properties.bytes(0x0002) ?? []
        let list = try properties.bytes(0x0003) ?? []
        let strings = try properties.bytes(0x0004) ?? []
        for offset in stride(from: 0, to: list.count - 7, by: 8) {
            let key = try list.u32(offset)
            let info = try list.u16(offset + 4), index = try list.u16(offset + 6)
            guard index < 0x7FFF else { continue }
            let guidIndex = Int(info >> 1)
            let guid: [UInt8]
            switch guidIndex {
            case 1: guid = NameMap.psMAPI
            case 2: guid = NameMap.psPublicStrings
            default:
                let start = (guidIndex - 3) * 16
                guard start >= 0, start + 16 <= guids.count else { continue }
                guid = Array(guids[start..<start + 16])
            }
            let name: Name
            if info & 1 == 0 {
                name = .id(key)
            } else {
                let start = Int(key)
                guard let length = try? strings.u32(start), Int(length) <= strings.count - start - 4 else { continue }
                name = .string(Array(strings[start + 4..<start + 4 + Int(length)]))
            }
            entries[0x8000 + index] = (guid, name)
        }
    }
}
