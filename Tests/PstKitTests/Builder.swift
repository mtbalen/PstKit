import Foundation
@testable import PstKit

/// Builds small PST files by hand, structure by structure, as MS-PST lays them out: blocks with their trailers, B-tree
/// pages, heaps, property and table contexts, subnode lists and data arrays. The tests read them back, so every layer
/// of the reader is checked against the spec rather than only against the files that happen to be public, and the
/// fuzzing has a small file whose every byte matters.
struct PstBuilder {
    let format: PstFormat
    let encoding: PstEncoding
    private var blocks: [(bid: UInt64, data: [UInt8])] = []
    private var nodes: [NodeEntry] = []
    private var nextBlock: UInt64 = 1

    init(format: PstFormat = .unicode, encoding: PstEncoding = .none) {
        precondition(format != .unicode4K, "the builder writes 512-byte-page files")
        self.format = format
        self.encoding = encoding
    }

    var idSize: Int { format == .ansi ? 4 : 8 }
    var maxBlockData: Int { format == .ansi ? 8180 : 8176 }

    // MARK: Blocks and nodes

    mutating func addBlock(_ data: [UInt8], internal isInternal: Bool) -> UInt64 {
        let bid = nextBlock << 2 | (isInternal ? 2 : 0)
        nextBlock += 1
        blocks.append((bid, data))
        return bid
    }

    /// Data of any size: one block, or an XBLOCK listing several.
    mutating func addData(_ data: [UInt8]) -> UInt64 {
        if data.count <= maxBlockData { return addBlock(data, internal: false) }
        var ids: [UInt64] = []
        for start in stride(from: 0, to: data.count, by: maxBlockData) {
            ids.append(addBlock(Array(data[start..<min(start + maxBlockData, data.count)]), internal: false))
        }
        var x: [UInt8] = [1, 1]
        put16(&x, UInt16(ids.count))
        put32(&x, UInt32(data.count))
        for id in ids { putID(&x, id) }
        return addBlock(x, internal: true)
    }

    /// Data as an XXBLOCK of XBLOCKs, `perBlock` bytes a data block and `perArray` blocks an XBLOCK: real files only
    /// reach for one past 8 MB, so the tests make one small.
    mutating func addTwoLevelData(_ data: [UInt8], perBlock: Int, perArray: Int) -> UInt64 {
        var arrays: [UInt64] = []
        let blocks = stride(from: 0, to: data.count, by: perBlock).map { Array(data[$0..<min($0 + perBlock, data.count)]) }
        for start in stride(from: 0, to: blocks.count, by: perArray) {
            let group = blocks[start..<min(start + perArray, blocks.count)]
            var x: [UInt8] = [1, 1]
            put16(&x, UInt16(group.count))
            put32(&x, UInt32(group.reduce(0) { $0 + $1.count }))
            for block in group { putID(&x, addBlock(block, internal: false)) }
            arrays.append(addBlock(x, internal: true))
        }
        var xx: [UInt8] = [1, 2]
        put16(&xx, UInt16(arrays.count))
        put32(&xx, UInt32(data.count))
        for id in arrays { putID(&xx, id) }
        return addBlock(xx, internal: true)
    }

    /// Subnodes as an SIBLOCK over SLBLOCKs of `perList` entries each.
    mutating func addTwoLevelSubnodes(_ entries: [SubnodeEntry], perList: Int) -> UInt64 {
        let sorted = entries.sorted { $0.nid < $1.nid }
        var lists: [(UInt32, UInt64)] = []
        for start in stride(from: 0, to: sorted.count, by: perList) {
            let group = Array(sorted[start..<min(start + perList, sorted.count)])
            lists.append((group[0].nid, addSubnodes(group)))
        }
        var s: [UInt8] = [2, 1]
        put16(&s, UInt16(lists.count))
        if format != .ansi { put32(&s, 0) }
        for (nid, bid) in lists { putID(&s, UInt64(nid)); putID(&s, bid) }
        return addBlock(s, internal: true)
    }

    /// An SLBLOCK listing subnodes.
    mutating func addSubnodes(_ entries: [SubnodeEntry]) -> UInt64 {
        guard !entries.isEmpty else { return 0 }
        var s: [UInt8] = [2, 0]
        put16(&s, UInt16(entries.count))
        if format != .ansi { put32(&s, 0) }
        for entry in entries.sorted(by: { $0.nid < $1.nid }) {
            putID(&s, UInt64(entry.nid)); putID(&s, entry.bidData); putID(&s, entry.bidSub)
        }
        return addBlock(s, internal: true)
    }

    mutating func addNode(_ nid: UInt32, data: UInt64, sub: UInt64 = 0, parent: UInt32 = 0) {
        nodes.append(NodeEntry(nid: nid, bidData: data, bidSub: sub, parent: parent))
    }

    // MARK: The file

    func build() -> [UInt8] {
        var file = [UInt8](repeating: 0, count: 1024)
        var bbt: [[UInt8]] = []   // leaf entries
        var pageBid: UInt64 = 0x1_0000 << 2
        func align(_ n: Int) { while file.count % n != 0 { file.append(0) } }

        for block in blocks.sorted(by: { $0.bid < $1.bid }) {
            align(64)
            let offset = file.count
            var data = block.data
            if block.bid & 2 == 0 {
                switch encoding {
                case .none: break
                case .permute: Crypt.encodePermute(&data)
                case .cyclic: Crypt.encodeCyclic(&data, key: UInt32(truncatingIfNeeded: block.bid))
                }
            }
            let trailer = format == .ansi ? 12 : 16
            let total = (data.count + trailer + 63) / 64 * 64
            file += data
            file += [UInt8](repeating: 0, count: total - trailer - data.count)
            put16(&file, UInt16(data.count)); put16(&file, 0)
            if format == .ansi { put32(&file, UInt32(block.bid)); put32(&file, 0) } else { put32(&file, 0); put64(&file, block.bid) }
            var entry: [UInt8] = []
            putID(&entry, block.bid); putID(&entry, UInt64(offset)); put16(&entry, UInt16(block.data.count)); put16(&entry, 1)
            if format != .ansi { put32(&entry, 0) }
            bbt.append(entry)
        }
        var nbt: [[UInt8]] = []
        for node in nodes.sorted(by: { $0.nid < $1.nid }) {
            var entry: [UInt8] = []
            putID(&entry, UInt64(node.nid)); putID(&entry, node.bidData); putID(&entry, node.bidSub)
            put32(&entry, node.parent)
            if format != .ansi { put32(&entry, 0) }
            nbt.append(entry)
        }

        /// Writes a tree of pages over `leaves` and returns its root.
        func tree(_ leaves: [[UInt8]], type: UInt8) -> (bid: UInt64, offset: Int) {
            let capacity = format == .ansi ? 496 : 488
            var level = 0
            var entries = leaves
            while true {
                let size = entries.first?.count ?? (format == .ansi ? 12 : 24)
                let perPage = min(capacity / size, 255)
                var parents: [[UInt8]] = []
                var chunks: [[[UInt8]]] = stride(from: 0, to: max(entries.count, 1), by: perPage).map {
                    Array(entries[$0..<min($0 + perPage, entries.count)])
                }
                if chunks.isEmpty { chunks = [[]] }
                for chunk in chunks {
                    align(512)
                    let offset = file.count
                    pageBid += 4
                    var page = [UInt8](repeating: 0, count: 512)
                    var cursor = 0
                    for entry in chunk { page.replaceSubrange(cursor..<cursor + entry.count, with: entry); cursor += entry.count }
                    let meta = format == .ansi ? 496 : 488
                    page[meta] = UInt8(chunk.count); page[meta + 1] = UInt8(perPage); page[meta + 2] = UInt8(size)
                    page[meta + 3] = UInt8(level)
                    let t = format == .ansi ? 500 : 496
                    page[t] = type; page[t + 1] = type
                    var back: [UInt8] = []
                    if format == .ansi { put32(&back, UInt32(pageBid)) } else { put64(&back, pageBid) }
                    page.replaceSubrange(504..<504 + back.count, with: back)
                    file += page
                    var parent: [UInt8] = []
                    let key = chunk.first.map { Array($0.prefix(idSize)) } ?? [UInt8](repeating: 0, count: idSize)
                    parent += key; putID(&parent, pageBid); putID(&parent, UInt64(offset))
                    parents.append(parent)
                }
                if parents.count == 1 {
                    let p = parents[0]
                    return (readID(p, idSize), Int(readID(p, idSize * 2)))
                }
                entries = parents
                level += 1
            }
        }
        let bbtRoot = tree(bbt, type: 0x80)
        let nbtRoot = tree(nbt, type: 0x81)
        align(512)

        // The header.
        var h = [UInt8](repeating: 0, count: 564)
        h.replaceSubrange(0..<4, with: [0x21, 0x42, 0x44, 0x4E])
        h[8] = 0x53; h[9] = 0x4D
        let crypt: UInt8 = switch encoding { case .none: 0; case .permute: 1; case .cyclic: 2 }
        if format == .ansi {
            h[10] = 14; h[12] = 19; h[14] = 1; h[15] = 1
            set32(&h, 168, UInt32(file.count))
            set32(&h, 184, UInt32(nbtRoot.bid)); set32(&h, 188, UInt32(nbtRoot.offset))
            set32(&h, 192, UInt32(bbtRoot.bid)); set32(&h, 196, UInt32(bbtRoot.offset))
            h[460] = 0x80; h[461] = crypt
        } else {
            h[10] = 23; h[12] = 19; h[14] = 1; h[15] = 1
            set64(&h, 184, UInt64(file.count))
            set64(&h, 216, nbtRoot.bid); set64(&h, 224, UInt64(nbtRoot.offset))
            set64(&h, 232, bbtRoot.bid); set64(&h, 240, UInt64(bbtRoot.offset))
            h[512] = 0x80; h[513] = crypt
        }
        file.replaceSubrange(0..<564, with: h)
        return file
    }

    // MARK: Byte helpers

    func putID(_ out: inout [UInt8], _ value: UInt64) {
        if format == .ansi { put32(&out, UInt32(truncatingIfNeeded: value)) } else { put64(&out, value) }
    }
    func readID(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<idSize { v |= UInt64(bytes[offset + i]) << (8 * UInt64(i)) }
        return v
    }
}

func put16(_ out: inout [UInt8], _ v: UInt16) { out += [UInt8(v & 0xFF), UInt8(v >> 8)] }
func put32(_ out: inout [UInt8], _ v: UInt32) { for s in stride(from: 0, to: 32, by: 8) { out.append(UInt8((v >> UInt32(s)) & 0xFF)) } }
func put64(_ out: inout [UInt8], _ v: UInt64) { for s in stride(from: 0, to: 64, by: 8) { out.append(UInt8((v >> UInt64(s)) & 0xFF)) } }
func set32(_ out: inout [UInt8], _ at: Int, _ v: UInt32) { var b: [UInt8] = []; put32(&b, v); out.replaceSubrange(at..<at + 4, with: b) }
func set64(_ out: inout [UInt8], _ at: Int, _ v: UInt64) { var b: [UInt8] = []; put64(&b, v); out.replaceSubrange(at..<at + 8, with: b) }
func utf16(_ s: String) -> [UInt8] { s.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } }

/// A heap on a node, one block, its items added in order (MS-PST 2.3.1).
struct HeapBuilder {
    let signature: UInt8
    var items: [[UInt8]] = []
    var userRoot: UInt32 = 0

    init(_ signature: UInt8) { self.signature = signature }

    mutating func add(_ item: [UInt8]) -> UInt32 {
        items.append(item)
        return UInt32(items.count) << 5
    }

    func bytes() -> [UInt8] {
        var out: [UInt8] = [0, 0, 0xEC, signature]
        put32(&out, userRoot)
        put32(&out, 0)
        var offsets: [UInt16] = [UInt16(out.count)]
        for item in items {
            out += item
            offsets.append(UInt16(out.count))
        }
        if out.count % 2 != 0 { out.append(0) }
        let map = out.count
        put16(&out, UInt16(items.count)); put16(&out, 0)
        for offset in offsets { put16(&out, offset) }
        out[0] = UInt8(map & 0xFF); out[1] = UInt8(map >> 8)
        return out
    }
}

/// A property for the builders: id, type and value as MS-OXCDATA lays it out.
struct Prop {
    var id: UInt16, type: UInt16, value: [UInt8]
    static func string(_ id: UInt16, _ s: String) -> Prop { Prop(id: id, type: 0x001F, value: utf16(s)) }
    static func ansi(_ id: UInt16, _ s: String) -> Prop { Prop(id: id, type: 0x001E, value: Array(s.utf8)) }
    static func int(_ id: UInt16, _ v: Int32) -> Prop { var b: [UInt8] = []; put32(&b, UInt32(bitPattern: v)); return Prop(id: id, type: 3, value: b) }
    static func bool(_ id: UInt16, _ v: Bool) -> Prop { Prop(id: id, type: 0x000B, value: [v ? 1 : 0, 0, 0, 0]) }
    static func binary(_ id: UInt16, _ v: [UInt8]) -> Prop { Prop(id: id, type: 0x0102, value: v) }
    static func time(_ id: UInt16, _ date: Date) -> Prop {
        var b: [UInt8] = []
        put64(&b, UInt64((date.timeIntervalSince1970 + 11_644_473_600) * 10_000_000))
        return Prop(id: id, type: 0x0040, value: b)
    }
}

extension PstBuilder {
    /// A property context's heap, values over 3 KB put in subnodes (returned for the node's subnode list).
    mutating func propertyContext(_ props: [Prop], subnodes: inout [SubnodeEntry], nextSubnode: inout UInt32) -> [UInt8] {
        var heap = HeapBuilder(0xBC)
        var records: [(UInt16, [UInt8])] = []
        for prop in props.sorted(by: { $0.id < $1.id }) {
            var record: [UInt8] = []
            put16(&record, prop.type)
            let fixed: Int? = switch prop.type { case 2: 2; case 3, 4, 0x0A, 0x0B: 4; default: nil }
            if let fixed, fixed <= 4 {
                var value = prop.value
                while value.count < 4 { value.append(0) }
                record += value.prefix(4)
            } else if prop.value.count > 3072 {
                let nid = nextSubnode
                nextSubnode += 0x20
                subnodes.append(SubnodeEntry(nid: nid, bidData: addData(prop.value), bidSub: 0))
                put32(&record, nid)
            } else {
                put32(&record, prop.value.isEmpty ? 0 : heap.add(prop.value))
            }
            records.append((prop.id, record))
        }
        var leaf: [UInt8] = []
        for (id, record) in records { put16(&leaf, id); leaf += record }
        let leafHID = heap.add(leaf)
        var header: [UInt8] = [0xB5, 2, 6, 0]
        put32(&header, leafHID)
        heap.userRoot = heap.add(header)
        return heap.bytes()
    }

    /// A table context's heap: rows of the given properties, each keyed by its row id (MS-PST 2.3.4).
    func tableContext(_ rows: [(id: UInt32, props: [Prop])]) -> [UInt8] {
        var heap = HeapBuilder(0x7C)
        // Columns: the row id and version, then every property any row has, laid out 8-byte, 4-byte, 1-byte.
        var columnTypes: [UInt16: UInt16] = [:]
        for row in rows { for p in row.props { columnTypes[p.id] = p.type } }
        func width(_ type: UInt16) -> Int { switch type { case 0x14, 0x40, 5, 6, 7: 8; case 0x0B: 1; case 2: 2; default: 4 } }
        var columns: [(id: UInt16, type: UInt16, offset: Int, size: Int, bit: Int)] = [
            (0x67F2, 3, 0, 4, 0), (0x67F3, 3, 4, 4, 1),
        ]
        var offset = 8
        for size in [8, 4, 2, 1] {
            for (id, type) in columnTypes.sorted(by: { $0.key < $1.key }) where width(type) == size {
                columns.append((id, type, offset, size, columns.count))
                offset += size
            }
        }
        let end4 = columns.filter { $0.size >= 4 }.map { $0.offset + $0.size }.max() ?? 8
        let end2 = max(end4, columns.filter { $0.size == 2 }.map { $0.offset + $0.size }.max() ?? 0)
        let end1 = max(end2, columns.filter { $0.size == 1 }.map { $0.offset + $0.size }.max() ?? 0)
        let rowSize = end1 + (columns.count + 7) / 8
        var matrix: [UInt8] = []
        for row in rows {
            var bytes = [UInt8](repeating: 0, count: rowSize)
            func setCell(_ column: (id: UInt16, type: UInt16, offset: Int, size: Int, bit: Int), _ value: [UInt8]) {
                bytes.replaceSubrange(column.offset..<column.offset + column.size, with: value.prefix(column.size))
                bytes[end1 + column.bit / 8] |= 0x80 >> UInt8(column.bit % 8)
            }
            var id: [UInt8] = []; put32(&id, row.id)
            setCell(columns[0], id)
            setCell(columns[1], [0, 0, 0, 0])
            for column in columns.dropFirst(2) {
                guard let prop = row.props.first(where: { $0.id == column.id }) else { continue }
                if [0x1F, 0x1E, 0x102, 0x101F].contains(column.type) {
                    var hnid: [UInt8] = []
                    put32(&hnid, heap.add(prop.value))
                    setCell(column, hnid)
                } else {
                    setCell(column, prop.value)
                }
            }
            matrix += bytes
        }
        let rowsHID = rows.isEmpty ? 0 : heap.add(matrix)
        let valueSize = format == .ansi ? 2 : 4
        var index: [UInt8] = []
        for (n, row) in rows.enumerated().sorted(by: { $0.element.id < $1.element.id }) {
            put32(&index, row.id)
            if valueSize == 2 { put16(&index, UInt16(n)) } else { put32(&index, UInt32(n)) }
        }
        let indexLeaf = rows.isEmpty ? 0 : heap.add(index)
        var bth: [UInt8] = [0xB5, 4, UInt8(valueSize), 0]
        put32(&bth, indexLeaf)
        let bthHID = heap.add(bth)
        var info: [UInt8] = [0x7C, UInt8(columns.count)]
        put16(&info, UInt16(end4)); put16(&info, UInt16(end2)); put16(&info, UInt16(end1)); put16(&info, UInt16(rowSize))
        put32(&info, bthHID); put32(&info, rowsHID); put32(&info, 0)
        for column in columns {
            put32(&info, UInt32(column.id) << 16 | UInt32(column.type))
            put16(&info, UInt16(column.offset)); info.append(UInt8(column.size)); info.append(UInt8(column.bit))
        }
        heap.userRoot = heap.add(info)
        return heap.bytes()
    }
}

/// A small mailbox: a store, the folder tree (root, top of the store, Inbox), and one message in the Inbox with two
/// recipients, a categories named property, an attachment of 20,000 bytes (three blocks under an XBLOCK) and an
/// attached message.
enum Fixture {
    static let sent = Date(timeIntervalSince1970: 1_700_000_000)
    static let attachmentBytes: [UInt8] = (0..<20_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
    static let messageNID: UInt32 = 0x20_0024

    static func mailbox(format: PstFormat = .unicode, encoding: PstEncoding = .none) -> [UInt8] {
        var b = PstBuilder(format: format, encoding: encoding)
        var noSubs: [SubnodeEntry] = []
        var nextSub: UInt32 = 0x1000_003F

        // The store, naming the top of the store (0x8022) in its entry id.
        var entryID = [UInt8](repeating: 0, count: 20)
        put32(&entryID, 0x8022)
        let store = b.propertyContext([.string(0x3001, "Synthetic store"), .binary(0x35E0, entryID)],
                                      subnodes: &noSubs, nextSubnode: &nextSub)
        b.addNode(0x21, data: b.addData(store))

        // The name map: 0x8000 is PS_PUBLIC_STRINGS "Keywords", the categories.
        var entries: [UInt8] = []
        put32(&entries, 0); put16(&entries, 2 << 1 | 1); put16(&entries, 0)
        var strings: [UInt8] = []
        put32(&strings, UInt32(utf16("Keywords").count)); strings += utf16("Keywords")
        let names = b.propertyContext([.binary(0x0002, []), .binary(0x0003, entries), .binary(0x0004, strings)],
                                      subnodes: &noSubs, nextSubnode: &nextSub)
        b.addNode(0x61, data: b.addData(names))

        // Folders.
        func folder(_ nid: UInt32, _ name: String, parent: UInt32, children: [UInt32], messages: [UInt32]) {
            let pc = b.propertyContext([.string(0x3001, name), .int(0x3602, Int32(messages.count)), .int(0x3603, 0),
                                        .bool(0x360A, !children.isEmpty)], subnodes: &noSubs, nextSubnode: &nextSub)
            b.addNode(nid, data: b.addData(pc), parent: parent)
            b.addNode(nid & ~0x1F | 0x0D, data: b.addData(b.tableContext(children.map { ($0, [Prop.int(0x3602, 0)]) })))
            b.addNode(nid & ~0x1F | 0x0E, data: b.addData(b.tableContext(messages.map { ($0, [Prop.string(0x0037, "listed")]) })))
            b.addNode(nid & ~0x1F | 0x0F, data: b.addData(b.tableContext([])))
        }
        folder(0x122, "", parent: 0x122, children: [0x8022], messages: [])
        folder(0x8022, "Top of Personal Folders", parent: 0x122, children: [0x8042], messages: [])
        folder(0x8042, "Inbox", parent: 0x8022, children: [], messages: [messageNID])

        // The attached message, a subnode of its attachment.
        var innerSubs: [SubnodeEntry] = []
        let innerPC = b.propertyContext([.string(0x001A, "IPM.Note"), .string(0x0037, "Inner message"),
                                         .string(0x1000, "The attached message's body.")],
                                        subnodes: &innerSubs, nextSubnode: &nextSub)
        let innerNID: UInt32 = 0x0000_2024
        let innerData = b.addData(innerPC)

        // Attachment one: a file in a subnode of its own.
        var attachmentSubs: [SubnodeEntry] = []
        let attachment1 = b.propertyContext([.string(0x3707, "numbers.bin"), .int(0x3705, 1),
                                             .string(0x370E, "application/octet-stream"),
                                             .int(0x0E20, Int32(attachmentBytes.count)),
                                             .binary(0x3701, attachmentBytes)],
                                            subnodes: &attachmentSubs, nextSubnode: &nextSub)
        // Attachment two: an attached message, its object value the subnode's id and size.
        var object: [UInt8] = []
        put32(&object, innerNID); put32(&object, UInt32(innerPC.count))
        let a2Subs = [SubnodeEntry(nid: innerNID, bidData: innerData, bidSub: 0)]
        let attachment2 = HeapBuilderProps.objectAttachment(object: object).bytes()

        // The message.
        var messageSubs: [SubnodeEntry] = []
        let messageProps: [Prop] = [
            .string(0x001A, "IPM.Note"), .string(0x0037, "\u{1}\u{1}Quarterly figures"),
            .string(0x1000, "Please find the figures attached."), .string(0x0C1A, "Ada Lovelace"),
            .string(0x0C1F, "ada@example.com"), .string(0x0C1E, "SMTP"), .time(0x0039, sent),
            .time(0x0E06, sent.addingTimeInterval(60)), .binary(0x0071, Array(repeating: 0xAB, count: 22)),
            .string(0x1035, "<figures@example.com>"), .string(0x1042, "<request@example.com>"),
            .ansi(0x0E04, "Charles Babbage"),
            Prop(id: 0x8000, type: 0x101F, value: multiString(["Finance", "Follow up"])),
            .string(0x1013, String(repeating: "<p>A long HTML body.</p>", count: 200)),
        ]
        let messagePC = b.propertyContext(messageProps, subnodes: &messageSubs, nextSubnode: &nextSub)
        let recipients = b.tableContext([
            (0, [.int(0x0C15, 1), .string(0x3001, "Charles Babbage"), .string(0x3003, "charles@example.com"),
                 .string(0x3002, "SMTP")]),
            (1, [.int(0x0C15, 2), .string(0x3001, "Mary Somerville"), .string(0x3003, "mary@example.com"),
                 .string(0x3002, "SMTP")]),
        ])
        let attachmentTable = b.tableContext([(0x8025, [.int(0x3705, 1)]), (0x8045, [.int(0x3705, 5)])])
        messageSubs += [
            SubnodeEntry(nid: 0x692, bidData: b.addData(recipients), bidSub: 0),
            SubnodeEntry(nid: 0x671, bidData: b.addData(attachmentTable), bidSub: 0),
            SubnodeEntry(nid: 0x8025, bidData: b.addData(attachment1), bidSub: b.addSubnodes(attachmentSubs)),
            SubnodeEntry(nid: 0x8045, bidData: b.addData(attachment2), bidSub: b.addSubnodes(a2Subs)),
        ]
        b.addNode(messageNID, data: b.addData(messagePC), sub: b.addSubnodes(messageSubs), parent: 0x8042)
        return b.build()
    }

    /// A PST multi-valued string: a count, an offset for each, then the strings.
    static func multiString(_ values: [String]) -> [UInt8] {
        var out: [UInt8] = []
        put32(&out, UInt32(values.count))
        var offset = 4 + 4 * values.count
        var data: [UInt8] = []
        for value in values {
            put32(&out, UInt32(offset))
            let bytes = utf16(value)
            data += bytes
            offset += bytes.count
        }
        return out + data
    }
}

/// The attached-message attachment's property context, built by hand: its PR_ATTACH_DATA_OBJ is an object whose heap
/// item holds the subnode id and size, which the generic builder doesn't make.
enum HeapBuilderProps {
    static func objectAttachment(object: [UInt8]) -> HeapBuilder {
        var heap = HeapBuilder(0xBC)
        let name = heap.add(utf16("Inner message.msg"))
        let objectHID = heap.add(object)
        var leaf: [UInt8] = []
        func record(_ id: UInt16, _ type: UInt16, _ value: UInt32) { put16(&leaf, id); put16(&leaf, type); put32(&leaf, value) }
        record(0x3001, 0x001F, name)
        record(0x3701, 0x000D, objectHID)
        record(0x3705, 0x0003, 5)
        let leafHID = heap.add(leaf)
        var header: [UInt8] = [0xB5, 2, 6, 0]
        put32(&header, leafHID)
        heap.userRoot = heap.add(header)
        return heap
    }
}
