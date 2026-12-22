import Compression
import Foundation

/// A node's entry in the node B-tree: where its data and its subnodes are.
struct NodeEntry: Sendable, Hashable {
    var nid: UInt32
    var bidData: UInt64
    var bidSub: UInt64
    var parent: UInt32
}

/// A block's entry in the block B-tree.
struct BlockEntry: Sendable, Hashable {
    var bid: UInt64
    var offset: Int
    /// The bytes stored, before any decompression.
    var size: Int
    var refs: Int
}

/// A node within a node: a message's recipient table, an attachment, a long property value.
struct SubnodeEntry: Sendable, Hashable {
    var nid: UInt32
    var bidData: UInt64
    var bidSub: UInt64
}

/// The node database (MS-PST 2.2): two B-trees, one from node ids to their data and subnodes, one from block ids to
/// where the blocks are, and the blocks themselves. Everything above it sees nodes as runs of bytes.
///
/// Damaged files are met at every step: a page must say it's the page expected, at the level expected; a block's
/// trailer must agree with its entry; trees are walked to a fixed depth and never through the same page twice.
final class NDB: @unchecked Sendable {
    let source: ByteSource
    let header: Header
    var format: PstFormat { header.format }

    /// The largest block, after decompression, PstKit will build: 8 KB in a 512-byte-page file, 64 KB with 4 KB pages.
    var maxBlockSize: Int { format == .unicode4K ? 65536 : 8192 }

    private let lock = NSLock()
    private var pageCache: [Int: Page] = [:]
    private var pageCacheBytes = 0
    /// Recently read B-tree pages are kept, as every block read looks its block up from the root: the upper pages are
    /// read again and again. 8 MB is a few thousand pages, enough for the whole of most trees' upper levels.
    private let pageCacheLimit = 8 << 20

    init(source: ByteSource) throws {
        self.source = source
        let first = try source.bytes(at: 0, count: min(source.size, 564))
        header = try Header(first)
    }

    // MARK: Pages

    static let bbtPage: UInt8 = 0x80, nbtPage: UInt8 = 0x81

    struct Page: Sendable {
        var bytes: [UInt8]
        var level: Int
        var count: Int
        var entrySize: Int
    }

    /// The B-tree page at `ref`, checked to be of `type` and, if given, at `level`.
    func page(_ ref: BlockRef, type: UInt8, level: Int?) throws -> Page {
        lock.lock()
        if let cached = pageCache[ref.offset] {
            lock.unlock()
            if let level, cached.level != level { throw PstError.corrupt("a B-tree page at the wrong level") }
            return cached
        }
        lock.unlock()

        let size = format.pageSize
        let bytes = try source.bytes(at: ref.offset, count: size)
        let trailer: Int, capacity: Int, count: Int, entrySize: Int, pageLevel: Int, back: UInt64
        switch format {
        case .ansi:
            trailer = 500; capacity = 496
            count = Int(bytes[496]); entrySize = Int(bytes[498]); pageLevel = Int(bytes[499])
            back = UInt64(try bytes.u32(504))
        case .unicode:
            trailer = 496; capacity = 488
            count = Int(bytes[488]); entrySize = Int(bytes[490]); pageLevel = Int(bytes[491])
            back = try bytes.u64(504)
        case .unicode4K:
            trailer = 4072; capacity = 4056
            count = Int(try bytes.u16(4056)); entrySize = Int(bytes[4060]); pageLevel = Int(bytes[4061])
            back = try bytes.u64(4080)
        }
        guard bytes[trailer] == type, bytes[trailer + 1] == type else {
            throw PstError.corrupt(String(format: "expected a B-tree page (type %02X) at offset %d", type, ref.offset))
        }
        if let level, pageLevel != level { throw PstError.corrupt("a B-tree page at the wrong level") }
        let minimum: Int
        if pageLevel > 0 {
            minimum = format.idSize * 3
        } else {
            minimum = type == NDB.bbtPage ? format.idSize * 2 + 4 : format.idSize * 3 + 4
        }
        guard entrySize >= minimum, count * entrySize <= capacity else {
            throw PstError.corrupt("a B-tree page whose entries don't fit it")
        }
        // The page's own id must be the one it was reached by: a pointer into the wrong place stops here.
        guard back & ~1 == ref.bid & ~1 else { throw PstError.corrupt("a B-tree page reached by the wrong id") }
        let page = Page(bytes: bytes, level: pageLevel, count: count, entrySize: entrySize)

        lock.lock()
        if pageCacheBytes + size > pageCacheLimit {
            pageCache.removeAll(keepingCapacity: true)
            pageCacheBytes = 0
        }
        pageCache[ref.offset] = page
        pageCacheBytes += size
        lock.unlock()
        return page
    }

    /// The id stored at `offset`: 4 bytes in ANSI, 8 otherwise.
    @inline(__always)
    func id(_ bytes: [UInt8], _ offset: Int) throws -> UInt64 {
        format.isAnsi ? UInt64(try bytes.u32(offset)) : try bytes.u64(offset)
    }

    /// A B-tree is never deeper than this: Outlook's are three or four levels for millions of items.
    static let maxDepth = 12

    /// The leaf page and entry index for `key`, or nil if the tree doesn't hold it. Keys are compared with their lowest
    /// bit cleared, as MS-PST reserves it.
    func search(_ root: BlockRef, type: UInt8, key: UInt64) throws -> (Page, Int)? {
        var ref = root
        var level: Int?
        for _ in 0..<NDB.maxDepth {
            let page = try self.page(ref, type: type, level: level)
            if page.level == 0 {
                // Entries are sorted: a binary search finds the key in a few steps.
                var low = 0, high = page.count - 1
                while low <= high {
                    let mid = (low + high) / 2
                    let k = try id(page.bytes, mid * page.entrySize) & keyMask(type)
                    if k == key { return (page, mid) }
                    if k < key { low = mid + 1 } else { high = mid - 1 }
                }
                return nil
            }
            // The last entry whose key is at or below the one wanted leads to it.
            var chosen: Int?
            for index in 0..<page.count {
                let k = try id(page.bytes, index * page.entrySize) & keyMask(type)
                if k <= key { chosen = index } else { break }
            }
            guard let chosen else { return nil }
            let base = chosen * page.entrySize + format.idSize
            ref = BlockRef(bid: try id(page.bytes, base), offset: try checkedInt(try id(page.bytes, base + format.idSize)))
            level = page.level - 1
        }
        throw PstError.corrupt("a B-tree deeper than any Outlook writes")
    }

    private func keyMask(_ type: UInt8) -> UInt64 {
        type == NDB.bbtPage ? ~UInt64(1) : 0xFFFF_FFFF
    }

    /// Every leaf entry of a tree, in order, as long as `visit` returns true. A page reached twice (a loop, as only
    /// damage makes) is skipped.
    func walk(_ root: BlockRef, type: UInt8, _ visit: (Page, Int) throws -> Bool) throws {
        var seen = Set<Int>()
        func descend(_ ref: BlockRef, level: Int?, depth: Int) throws -> Bool {
            guard depth < NDB.maxDepth, seen.insert(ref.offset).inserted else { return true }
            let page = try self.page(ref, type: type, level: level)
            for index in 0..<page.count {
                if page.level == 0 {
                    if try !visit(page, index) { return false }
                } else {
                    let base = index * page.entrySize + format.idSize
                    let child = BlockRef(bid: try id(page.bytes, base),
                                         offset: try checkedInt(try id(page.bytes, base + format.idSize)))
                    if try !descend(child, level: page.level - 1, depth: depth + 1) { return false }
                }
            }
            return true
        }
        _ = try descend(root, level: nil, depth: 0)
    }

    // MARK: Entries

    func blockEntry(_ page: Page, _ index: Int) throws -> BlockEntry {
        let base = index * page.entrySize
        let bid = try id(page.bytes, base)
        let offset = try checkedInt(try id(page.bytes, base + format.idSize))
        let size = Int(try page.bytes.u16(base + format.idSize * 2))
        let refs = Int(try page.bytes.u16(base + format.idSize * 2 + 2))
        return BlockEntry(bid: bid, offset: offset, size: size, refs: refs)
    }

    func nodeEntry(_ page: Page, _ index: Int) throws -> NodeEntry {
        let base = index * page.entrySize, size = format.idSize
        return NodeEntry(nid: UInt32(truncatingIfNeeded: try id(page.bytes, base)),
                         bidData: try id(page.bytes, base + size), bidSub: try id(page.bytes, base + size * 2),
                         parent: try page.bytes.u32(base + size * 3))
    }

    func findBlock(_ bid: UInt64) throws -> BlockEntry {
        guard let (page, index) = try search(header.bbtRoot, type: NDB.bbtPage, key: bid & ~1) else {
            throw PstError.notFound(String(format: "block %llX", bid))
        }
        return try blockEntry(page, index)
    }

    func findNode(_ nid: UInt32) throws -> NodeEntry {
        guard let (page, index) = try search(header.nbtRoot, type: NDB.nbtPage, key: UInt64(nid)) else {
            throw PstError.notFound(String(format: "node %X", nid))
        }
        return try nodeEntry(page, index)
    }

    func node(_ nid: UInt32) throws -> NodeEntry? {
        guard let (page, index) = try search(header.nbtRoot, type: NDB.nbtPage, key: UInt64(nid)) else { return nil }
        return try nodeEntry(page, index)
    }

    /// Every node in the file, in id order.
    func allNodes(_ visit: (NodeEntry) throws -> Bool) throws {
        try walk(header.nbtRoot, type: NDB.nbtPage) { page, index in try visit(try nodeEntry(page, index)) }
    }

    /// Every block in the file, in id order.
    func allBlocks(_ visit: (BlockEntry) throws -> Bool) throws {
        try walk(header.bbtRoot, type: NDB.bbtPage) { page, index in try visit(try blockEntry(page, index)) }
    }

    // MARK: Blocks

    /// Whether a block id names an internal block (an array of ids or a subnode list) rather than data.
    @inline(__always)
    static func isInternal(_ bid: UInt64) -> Bool { bid & 2 != 0 }

    /// A block's data: checked against its trailer, decoded, and for OST 2013 decompressed.
    func block(_ bid: UInt64) throws -> [UInt8] {
        let entry = try findBlock(bid)
        return try block(entry)
    }

    func block(_ entry: BlockEntry) throws -> [UInt8] {
        let trailerSize = format.blockTrailerSize, alignment = format.blockAlignment
        let total = (entry.size + trailerSize + alignment - 1) / alignment * alignment
        let raw = try source.bytes(at: entry.offset, count: total)
        let t = total - trailerSize
        let storedSize = Int(try raw.u16(t))
        let back: UInt64 = format.isAnsi ? UInt64(try raw.u32(t + 4)) : try raw.u64(t + 8)
        guard storedSize == entry.size, back & ~1 == entry.bid & ~1 else {
            throw PstError.corrupt(String(format: "block %llX doesn't match its trailer", entry.bid))
        }
        var data = Array(raw[0..<entry.size])
        if format == .unicode4K {
            let inflated = Int(try raw.u16(t + 18))
            if inflated != entry.size, inflated != 0 {
                guard header.encoding == .none else {
                    throw PstError.unsupportedCompression("a block both compressed and encoded")
                }
                data = try NDB.inflate(data, size: inflated)
            }
        }
        if !NDB.isInternal(entry.bid) {
            switch header.encoding {
            case .none: break
            case .permute: Crypt.decodePermute(&data)
            case .cyclic: Crypt.decodeCyclic(&data, key: UInt32(truncatingIfNeeded: entry.bid & ~1))
            }
        }
        return data
    }

    /// Deflated data (RFC 1951, perhaps wrapped as zlib's RFC 1950) decompressed to exactly `size` bytes. The size the
    /// trailer gives is the check: data that comes out at any other size, or whose zlib checksum disagrees, is refused.
    static func inflate(_ input: [UInt8], size: Int) throws -> [UInt8] {
        var body = input[...]
        var adler: UInt32?
        if input.count >= 6, input[0] & 0x0F == 8, (UInt16(input[0]) << 8 | UInt16(input[1])) % 31 == 0 {
            body = input[2..<input.count - 4]
            let tail = input.count - 4
            adler = UInt32(input[tail]) << 24 | UInt32(input[tail + 1]) << 16 | UInt32(input[tail + 2]) << 8
                | UInt32(input[tail + 3])
        }
        guard size > 0, size <= 1 << 20, !body.isEmpty else {
            throw PstError.unsupportedCompression("an implausible size")
        }
        // One byte more than expected, so output that runs long is caught rather than cut.
        var output = [UInt8](repeating: 0, count: size + 1)
        let produced = body.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                compression_decode_buffer(dst.baseAddress!, dst.count, src.baseAddress!, src.count, nil,
                                          COMPRESSION_ZLIB)
            }
        }
        guard produced == size else { throw PstError.unsupportedCompression("deflated data of the wrong size") }
        output.removeLast()
        if let adler, adler32(output) != adler {
            throw PstError.unsupportedCompression("deflated data whose checksum disagrees")
        }
        return output
    }

    static func adler32(_ bytes: [UInt8]) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        for chunk in stride(from: 0, to: bytes.count, by: 5552) {
            for byte in bytes[chunk..<min(chunk + 5552, bytes.count)] {
                a += UInt32(byte)
                b += a
            }
            a %= 65521
            b %= 65521
        }
        return b << 16 | a
    }

    // MARK: Data trees

    /// A node's data as a list of data blocks: one block, or an XBLOCK or XXBLOCK listing them (MS-PST 2.2.2.8.3.2).
    struct DataTree: Sendable {
        var blocks: [UInt64]
        /// The total size the array gives (the size of the one block, for a single block).
        var size: Int
    }

    /// The most data blocks one node can have: no more than the file has room for, as every block takes at least one
    /// unit of alignment. A damaged array that lists the same block a million times is refused here, before it's read.
    var maxTreeBlocks: Int { max(source.size / format.blockAlignment, 1) }

    /// The most bytes one node's data can come to: the file's size, or in a 4 KB-page file, where a block of 512 bytes
    /// on disk can inflate to 64 KB, 128 times that.
    var maxNodeData: Int { format == .unicode4K ? source.size * 128 : source.size }

    func dataTree(_ bid: UInt64) throws -> DataTree {
        guard bid != 0 else { return DataTree(blocks: [], size: 0) }
        guard NDB.isInternal(bid) else {
            let entry = try findBlock(bid)
            // In a 4 KB-page file the entry gives the compressed size; the true one is known once it's read.
            return DataTree(blocks: [bid], size: format == .unicode4K ? -1 : entry.size)
        }
        let top = try block(bid)
        let (level, ids, total) = try array(top)
        guard level == 1 || level == 2 else { throw PstError.corrupt("a data array of level \(level)") }
        if level == 1 {
            guard ids.count <= maxTreeBlocks else { throw PstError.corrupt("a data tree too large") }
            return DataTree(blocks: ids, size: total)
        }
        var leaves: [UInt64] = []
        for child in ids {
            guard NDB.isInternal(child) else { throw PstError.corrupt("an XXBLOCK pointing at data") }
            let (childLevel, childIDs, _) = try array(try block(child))
            guard childLevel == 1 else { throw PstError.corrupt("an XXBLOCK's child of level \(childLevel)") }
            leaves += childIDs
            guard leaves.count <= maxTreeBlocks else { throw PstError.corrupt("a data tree too large") }
        }
        return DataTree(blocks: leaves, size: total)
    }

    /// An XBLOCK or XXBLOCK's level, ids and total size.
    private func array(_ bytes: [UInt8]) throws -> (Int, [UInt64], Int) {
        guard bytes.count >= 8, bytes[0] == 1 else { throw PstError.corrupt("a data array without its signature") }
        let level = Int(bytes[1]), count = Int(try bytes.u16(2)), total = Int(try bytes.u32(4))
        guard 8 + count * format.idSize <= bytes.count else { throw PstError.corrupt("a data array longer than its block") }
        var ids: [UInt64] = []
        ids.reserveCapacity(count)
        for index in 0..<count { ids.append(try id(bytes, 8 + index * format.idSize)) }
        return (level, ids, total)
    }

    /// A node's data whole, refused if it would come to more than `limit` bytes.
    func data(_ bid: UInt64, limit requested: Int) throws -> [UInt8] {
        let limit = min(requested, maxNodeData)
        let tree = try dataTree(bid)
        if tree.size > limit { throw PstError.tooLarge(tree.size) }
        var out: [UInt8] = []
        if tree.size > 0 { out.reserveCapacity(tree.size) }
        for leaf in tree.blocks {
            let bytes = try block(leaf)
            guard out.count + bytes.count <= limit else { throw PstError.tooLarge(out.count + bytes.count) }
            out += bytes
        }
        return out
    }

    /// The data blocks of a node, each whole, for structures (heaps, table rows) that are laid out block by block.
    func dataBlocks(_ bid: UInt64, limit requested: Int) throws -> [[UInt8]] {
        let limit = min(requested, maxNodeData)
        let tree = try dataTree(bid)
        var out: [[UInt8]] = []
        var total = 0
        for leaf in tree.blocks {
            let bytes = try block(leaf)
            total += bytes.count
            guard total <= limit else { throw PstError.tooLarge(total) }
            out.append(bytes)
        }
        return out
    }

    // MARK: Subnodes

    /// A node's subnodes, by id: an SLBLOCK, or an SIBLOCK of them (MS-PST 2.2.2.8.3.3).
    func subnodes(_ bid: UInt64) throws -> [UInt32: SubnodeEntry] {
        guard bid != 0 else { return [:] }
        var out: [UInt32: SubnodeEntry] = [:]
        try subnodes(bid, level: nil, into: &out)
        return out
    }

    private func subnodes(_ bid: UInt64, level expected: Int?, into out: inout [UInt32: SubnodeEntry]) throws {
        let bytes = try block(bid)
        guard bytes.count >= 4, bytes[0] == 2 else { throw PstError.corrupt("a subnode list without its signature") }
        let level = Int(bytes[1]), count = Int(try bytes.u16(2))
        if let expected, level != expected { throw PstError.corrupt("a subnode list at the wrong level") }
        let start = format.isAnsi ? 4 : 8, size = format.idSize
        let entrySize = level == 0 ? size * 3 : size * 2
        guard start + count * entrySize <= bytes.count else { throw PstError.corrupt("a subnode list longer than its block") }
        for index in 0..<count {
            let base = start + index * entrySize
            let nid = UInt32(truncatingIfNeeded: try id(bytes, base))
            if level == 0 {
                out[nid] = SubnodeEntry(nid: nid, bidData: try id(bytes, base + size), bidSub: try id(bytes, base + size * 2))
            } else if level == 1 {
                try subnodes(try id(bytes, base + size), level: 0, into: &out)
            } else {
                throw PstError.corrupt("a subnode list of level \(level)")
            }
        }
    }
}
