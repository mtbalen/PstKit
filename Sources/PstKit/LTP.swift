import Foundation

/// A heap on a node (MS-PST 2.3.1): a node's data blocks carved into small items, each named by a heap id (HID). Property
/// and table contexts are built on one.
struct Heap: Sendable {
    let blocks: [[UInt8]]
    /// What the heap holds: 0xBC a property context, 0x7C a table context, 0xB5 a bare B-tree.
    let clientSignature: UInt8
    let userRoot: UInt32
    let format: PstFormat

    static let propertyContext: UInt8 = 0xBC, tableContext: UInt8 = 0x7C

    init(blocks: [[UInt8]], format: PstFormat) throws {
        guard let first = blocks.first, first.count >= 12 else { throw PstError.corrupt("an empty heap") }
        guard first[2] == 0xEC else { throw PstError.corrupt("a heap without its signature") }
        self.blocks = blocks
        self.format = format
        clientSignature = first[3]
        userRoot = try first.u32(4)
    }

    /// The item a HID names. HID 0 is no item at all, and comes back empty.
    func item(_ hid: UInt32) throws -> [UInt8] {
        guard hid != 0 else { return [] }
        guard hid & 0x1F == 0 else { throw PstError.corrupt("a node id where a heap id should be") }
        // A 4 KB-page file's blocks hold more items, so its HIDs give the index 14 bits and the block 13.
        let index: Int, blockIndex: Int
        if format == .unicode4K {
            index = Int((hid >> 5) & 0x3FFF); blockIndex = Int(hid >> 19)
        } else {
            index = Int((hid >> 5) & 0x7FF); blockIndex = Int(hid >> 16)
        }
        guard index >= 1, blockIndex < blocks.count else { throw PstError.corrupt("a heap id outside its heap") }
        let block = blocks[blockIndex]
        let map = Int(try block.u16(0))
        let count = Int(try block.u16(map))
        guard index <= count else { throw PstError.corrupt("a heap id beyond its page's items") }
        let start = Int(try block.u16(map + 4 + (index - 1) * 2)), end = Int(try block.u16(map + 4 + index * 2))
        guard start <= end, end <= block.count else { throw PstError.corrupt("a heap item outside its block") }
        return Array(block[start..<end])
    }
}

/// A B-tree on a heap (MS-PST 2.3.2): sorted records of a fixed key and value size.
struct HeapBTree: Sendable {
    let keySize: Int
    let valueSize: Int
    let levels: Int
    let root: UInt32

    init(heap: Heap, hid: UInt32) throws {
        let header = try heap.item(hid)
        guard header.count >= 8, header[0] == 0xB5 else { throw PstError.corrupt("a heap B-tree without its header") }
        keySize = Int(header[1]); valueSize = Int(header[2]); levels = Int(header[3])
        root = try header.u32(4)
        guard [2, 4, 8, 16].contains(keySize), valueSize >= 1, valueSize <= 32, levels <= 8 else {
            throw PstError.corrupt("a heap B-tree of an impossible shape")
        }
    }

    /// Every record, in key order.
    func records(_ heap: Heap) throws -> [(key: [UInt8], value: [UInt8])] {
        var out: [(key: [UInt8], value: [UInt8])] = []
        guard root != 0 else { return out }
        var seen = Set<UInt32>()
        func walk(_ hid: UInt32, level: Int) throws {
            guard seen.insert(hid).inserted else { throw PstError.corrupt("a heap B-tree that loops") }
            let bytes = try heap.item(hid)
            if level == 0 {
                let size = keySize + valueSize
                for start in stride(from: 0, to: bytes.count - size + 1, by: size) {
                    out.append((Array(bytes[start..<start + keySize]), Array(bytes[start + keySize..<start + size])))
                }
            } else {
                let size = keySize + 4
                for start in stride(from: 0, to: bytes.count - size + 1, by: size) {
                    try walk(try bytes.u32(start + keySize), level: level - 1)
                }
            }
        }
        try walk(root, level: levels)
        return out
    }
}

/// A property value as stored: inline, or a reference to a heap item or subnode.
enum RawValue: Sendable {
    case inline([UInt8])
    /// A heap id or subnode id (an HNID): which, by its low five bits.
    case reference(UInt32)
}

/// MAPI property types (MS-OXCDATA 2.11.1).
enum PropType {
    static let int16: UInt16 = 0x0002, int32: UInt16 = 0x0003, float: UInt16 = 0x0004, double: UInt16 = 0x0005,
               currency: UInt16 = 0x0006, appTime: UInt16 = 0x0007, error: UInt16 = 0x000A,
               boolean: UInt16 = 0x000B, object: UInt16 = 0x000D, int64: UInt16 = 0x0014,
               string8: UInt16 = 0x001E, unicode: UInt16 = 0x001F, systime: UInt16 = 0x0040, guid: UInt16 = 0x0048,
               serverID: UInt16 = 0x00FB, restriction: UInt16 = 0x00FD, ruleAction: UInt16 = 0x00FE,
               binary: UInt16 = 0x0102, multiple: UInt16 = 0x1000

    /// The size of a fixed-size value, or nil for one whose size varies.
    static func fixedSize(_ type: UInt16) -> Int? {
        switch type {
        case int16: 2
        case int32, float, error, boolean: 4
        case double, currency, appTime, int64, systime: 8
        case guid: 16
        default: nil
        }
    }
}

/// One object's properties: a message, a folder, an attachment, or a table row. Values are kept as stored and read
/// when asked for, so an attachment's megabytes stay in the file until wanted.
struct PropertySet: Sendable {
    var values: [UInt16: (type: UInt16, raw: RawValue)] = [:]
    let node: LTPNode

    /// The property's bytes, as MS-OXCDATA lays them out: a fixed value's little-endian bytes, a string's or binary's
    /// own bytes, a multi-valued one's packed list.
    func bytes(_ id: UInt16, limit: Int = PstFile.defaultValueLimit) throws -> [UInt8]? {
        guard let value = values[id] else { return nil }
        switch value.raw {
        case .inline(let bytes): return bytes
        case .reference(let hnid): return try node.read(hnid, limit: limit)
        }
    }

    func type(_ id: UInt16) -> UInt16? { values[id]?.type }

    func int(_ id: UInt16) -> Int? {
        guard let value = values[id], case .inline(let bytes) = value.raw, !bytes.isEmpty else { return nil }
        var number: UInt64 = 0
        for (i, byte) in bytes.prefix(8).enumerated() { number |= UInt64(byte) << (8 * UInt64(i)) }
        switch bytes.count {
        case 2: return Int(Int16(truncatingIfNeeded: number))
        case 4: return Int(Int32(truncatingIfNeeded: number))
        default: return Int(Int64(bitPattern: number))
        }
    }

    func bool(_ id: UInt16) -> Bool? { int(id).map { $0 & 0xFF != 0 } }

    /// A string property, Unicode or 8-bit (in `codepage`, else Windows-1252).
    func string(_ id: UInt16, codepage: Int? = nil) -> String? {
        guard let type = values[id]?.type, let bytes = try? bytes(id) else { return nil }
        switch type {
        case PropType.unicode: return Text.utf16(bytes)
        case PropType.string8: return Text.decode(bytes, codepage: codepage)
        default: return nil
        }
    }

    /// A time property (FILETIME) as a date.
    func date(_ id: UInt16) -> Date? {
        guard values[id]?.type == PropType.systime, let bytes = try? bytes(id), bytes.count >= 8 else { return nil }
        guard let filetime = try? bytes.u64(0), filetime > 0, filetime < 0x7FFF_FFFF_FFFF_FFFF else { return nil }
        return Date(timeIntervalSince1970: Double(filetime) / 10_000_000 - 11_644_473_600)
    }
}

/// A node opened for its LTP structures: its heap, if it has one, and its subnodes, through which large values and
/// nested objects are reached.
struct LTPNode: Sendable {
    let ndb: NDB
    let subnodes: [UInt32: SubnodeEntry]

    /// An HNID's bytes: a heap item, or a subnode's whole data.
    func read(_ hnid: UInt32, limit: Int) throws -> [UInt8] {
        guard hnid != 0 else { return [] }
        if hnid & 0x1F == 0 { return try heap().item(hnid) }
        guard let sub = subnodes[hnid] else { throw PstError.notFound(String(format: "subnode %X", hnid)) }
        return try ndb.data(sub.bidData, limit: limit)
    }

    private let heapBox: HeapBox

    init(ndb: NDB, subnodes: [UInt32: SubnodeEntry], heap: Heap?) {
        self.ndb = ndb
        self.subnodes = subnodes
        heapBox = HeapBox(heap)
    }

    func heap() throws -> Heap {
        guard let heap = heapBox.heap else { throw PstError.corrupt("a heap id in a node without a heap") }
        return heap
    }

    final class HeapBox: Sendable {
        let heap: Heap?
        init(_ heap: Heap?) { self.heap = heap }
    }

    /// The node whose data is `bidData` and subnodes `bidSub`, its heap read.
    static func open(_ ndb: NDB, bidData: UInt64, bidSub: UInt64) throws -> LTPNode {
        let blocks = try ndb.dataBlocks(bidData, limit: PstFile.defaultHeapLimit)
        let heap = try Heap(blocks: blocks, format: ndb.format)
        return LTPNode(ndb: ndb, subnodes: try ndb.subnodes(bidSub), heap: heap)
    }

    /// A subnode of this one, opened in its turn.
    func open(subnode nid: UInt32) throws -> LTPNode {
        guard let sub = subnodes[nid] else { throw PstError.notFound(String(format: "subnode %X", nid)) }
        return try LTPNode.open(ndb, bidData: sub.bidData, bidSub: sub.bidSub)
    }

    // MARK: Property context

    /// The node read as a property context (MS-PST 2.3.3).
    func properties() throws -> PropertySet {
        let heap = try self.heap()
        guard heap.clientSignature == Heap.propertyContext else { throw PstError.corrupt("expected a property context") }
        let tree = try HeapBTree(heap: heap, hid: heap.userRoot)
        guard tree.keySize == 2, tree.valueSize == 6 else { throw PstError.corrupt("a property context of the wrong shape") }
        var set = PropertySet(node: self)
        for record in try tree.records(heap) {
            let id = UInt16(record.key[0]) | UInt16(record.key[1]) << 8
            let type = try record.value.u16(0), raw = try record.value.u32(2)
            // Values of four bytes or fewer are kept in the record itself; the rest are referred to.
            if let size = PropType.fixedSize(type), size <= 4, type & PropType.multiple == 0 {
                set.values[id] = (type, .inline(Array(record.value[2..<2 + size])))
            } else {
                set.values[id] = (type, .reference(raw))
            }
        }
        return set
    }

    // MARK: Table context

    /// The node read as a table context (MS-PST 2.3.4).
    func table() throws -> Table {
        try Table(node: self)
    }
}

/// A table context: rows of properties, each row a fixed-size record of its columns' values. A folder's subfolders and
/// messages, a message's recipients and attachments, are each one.
struct Table: Sendable {
    struct Column: Sendable {
        var id: UInt16
        var type: UInt16
        var offset: Int
        var size: Int
        var bit: Int
    }

    let node: LTPNode
    let columns: [Column]
    let rowSize: Int
    /// Where in a row the cell existence bitmap starts.
    let bitmapOffset: Int
    /// Each row's id (for a folder's tables, the child's node id) and its place in the row matrix, in that order.
    let rows: [(id: UInt32, index: Int)]
    /// The row matrix: one heap item, or a subnode's data blocks.
    private let rowSource: RowSource

    enum RowSource: Sendable {
        case none
        case heap([UInt8])
        case blocks([UInt64], rowsPerBlock: Int)
    }

    init(node: LTPNode) throws {
        self.node = node
        let heap = try node.heap()
        guard heap.clientSignature == Heap.tableContext else { throw PstError.corrupt("expected a table context") }
        let info = try heap.item(heap.userRoot)
        guard info.count >= 22, info[0] == 0x7C else { throw PstError.corrupt("a table without its header") }
        let count = Int(info[1])
        let end1b = Int(try info.u16(6)), endBitmap = Int(try info.u16(8))
        let rowIndex = try info.u32(10), hnidRows = try info.u32(14)
        guard 22 + count * 8 <= info.count else { throw PstError.corrupt("a table whose columns run past its header") }
        var columns: [Column] = []
        for index in 0..<count {
            let base = 22 + index * 8
            let tag = try info.u32(base)
            let column = Column(id: UInt16(tag >> 16), type: UInt16(tag & 0xFFFF), offset: Int(try info.u16(base + 4)),
                                size: Int(info[base + 6]), bit: Int(info[base + 7]))
            guard column.offset + column.size <= endBitmap, end1b + column.bit / 8 < endBitmap || endBitmap == 0 else {
                throw PstError.corrupt("a table column outside its row")
            }
            columns.append(column)
        }
        self.columns = columns
        rowSize = endBitmap
        bitmapOffset = end1b

        var rows: [(id: UInt32, index: Int)] = []
        if rowIndex != 0 {
            let tree = try HeapBTree(heap: heap, hid: rowIndex)
            guard tree.keySize == 4 else { throw PstError.corrupt("a table row index of the wrong shape") }
            for record in try tree.records(heap) {
                let id = try record.key.u32(0)
                var index = 0
                for (i, byte) in record.value.prefix(4).enumerated() { index |= Int(byte) << (8 * i) }
                rows.append((id, index))
            }
        }
        rows.sort { $0.index < $1.index }
        self.rows = rows

        if hnidRows == 0 || rowSize == 0 {
            rowSource = .none
        } else if hnidRows & 0x1F == 0 {
            rowSource = .heap(try heap.item(hnidRows))
        } else {
            guard let sub = node.subnodes[hnidRows] else { throw PstError.notFound("a table's rows") }
            let tree = try node.ndb.dataTree(sub.bidData)
            var perBlock = Int.max
            if tree.blocks.count > 1 {
                // Rows never straddle blocks: each block holds as many whole rows as fit, the first as full as any.
                perBlock = try node.ndb.block(tree.blocks[0]).count / rowSize
                guard perBlock > 0 else { throw PstError.corrupt("a table row larger than a block") }
            }
            rowSource = .blocks(tree.blocks, rowsPerBlock: perBlock)
        }
    }

    /// The bytes of the row at `index` in the row matrix. A block read for one row is kept for the next, as rows are
    /// usually read in order.
    func row(at index: Int, cache: inout (UInt64, [UInt8])?) throws -> [UInt8] {
        switch rowSource {
        case .none:
            throw PstError.corrupt("a table with rows listed but none stored")
        case .heap(let bytes):
            let start = index * rowSize
            return try bytes.slice(start, rowSize)
        case .blocks(let blocks, let perBlock):
            let blockIndex = perBlock == Int.max ? 0 : index / perBlock
            let within = perBlock == Int.max ? index : index % perBlock
            guard blockIndex < blocks.count else { throw PstError.corrupt("a table row beyond its data") }
            let bid = blocks[blockIndex]
            let bytes: [UInt8]
            if let cached = cache, cached.0 == bid {
                bytes = cached.1
            } else {
                bytes = try node.ndb.block(bid)
                cache = (bid, bytes)
            }
            return try bytes.slice(within * rowSize, rowSize)
        }
    }

    /// The properties of a row: every column whose cell exists.
    func properties(row bytes: [UInt8]) throws -> PropertySet {
        var set = PropertySet(node: node)
        for column in columns {
            let byte = bitmapOffset + column.bit / 8
            guard byte < bytes.count, bytes[byte] & (0x80 >> UInt8(column.bit % 8)) != 0 else { continue }
            let cell = try bytes.slice(column.offset, column.size)
            if let size = PropType.fixedSize(column.type), size <= 8, column.type & PropType.multiple == 0,
               size == column.size {
                set.values[column.id] = (column.type, .inline(cell))
            } else if column.size == 4 {
                set.values[column.id] = (column.type, .reference(try cell.u32(0)))
            } else {
                set.values[column.id] = (column.type, .inline(cell))
            }
        }
        return set
    }

    /// Every row's properties, in order. A row that can't be read is skipped and counted.
    func allRows() throws -> [(id: UInt32, properties: PropertySet)] {
        var cache: (UInt64, [UInt8])?
        var out: [(id: UInt32, properties: PropertySet)] = []
        for row in rows {
            let bytes = try self.row(at: row.index, cache: &cache)
            out.append((row.id, try properties(row: bytes)))
        }
        return out
    }
}
