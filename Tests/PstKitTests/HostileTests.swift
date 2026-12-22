import Foundation
@testable import PstKit
import Testing

/// Files that aren't what they claim, and files damaged on purpose: each must fail with a typed error or read what it
/// can, never crash, hang or run away with memory.
@Suite struct HostileTests {
    @Test func notAnOutlookFile() {
        #expect(throws: PstError.notOutlookFile) { try PstFile(data: Data()) }
        #expect(throws: PstError.notOutlookFile) { try PstFile(data: Data("hello, world".utf8)) }
        #expect(throws: PstError.notOutlookFile) { try PstFile(data: Data([0xD0, 0xCF, 0x11, 0xE0] + [UInt8](repeating: 0, count: 600))) }
        var wrongClient = Fixture.mailbox()
        wrongClient[8] = 0x41; wrongClient[9] = 0x41
        #expect(throws: PstError.notOutlookFile) { try PstFile(data: Data(wrongClient)) }
    }

    @Test func truncatedHeader() {
        let file = Fixture.mailbox()
        #expect(throws: PstError.truncated) { try PstFile(data: Data(file.prefix(300))) }
    }

    @Test func unknownVersion() {
        var file = Fixture.mailbox()
        file[10] = 99
        #expect(throws: PstError.unsupportedVersion(99)) { try PstFile(data: Data(file)) }
    }

    @Test func encryptedFiles() {
        // Windows Information Protection (bCryptMethod 0x10) needs a key PstKit can't have.
        var protected = Fixture.mailbox()
        protected[513] = 0x10
        #expect(throws: PstError.encrypted("protected with Windows Information Protection, which needs the user's key")) {
            try PstFile(data: Data(protected))
        }
        var unknown = Fixture.mailbox(format: .ansi)
        unknown[461] = 7
        #expect(throws: PstError.encrypted("an unknown method (7)")) { try PstFile(data: Data(unknown)) }
    }

    @Test func wrongEncodingClaimed() throws {
        // A file whose header claims no encoding though its blocks are encoded opens, and its nodes fail one by one.
        var file = Fixture.mailbox(encoding: .permute)
        file[513] = 0
        let pst = try PstFile(data: Data(file))
        #expect(throws: PstError.self) { try pst.message(PstNID(Fixture.messageNID)) }
    }

    @Test func rootPagesOutOfTheFile() throws {
        var file = Fixture.mailbox()
        set64(&file, 224, UInt64(file.count + 4096))    // the node B-tree's root, past the end
        let pst = try PstFile(data: Data(file))
        #expect(throws: PstError.truncated) { try pst.rootFolder() }
        #expect(pst.displayName == nil)
    }

    @Test func aPageOfTheWrongType() throws {
        var file = Fixture.mailbox()
        set64(&file, 224, UInt64(0))   // points the node B-tree at the header
        let pst = try PstFile(data: Data(file))
        #expect(throws: PstError.self) { try pst.rootFolder() }
    }

    @Test func missingMessage() throws {
        let pst = try PstFile(data: Data(Fixture.mailbox()))
        #expect(throws: PstError.notFound("node 200044")) { try pst.message(PstNID(0x20_0044)) }
        #expect(throws: PstError.self) { try pst.folder(PstNID(Fixture.messageNID)) }
    }

    @Test func truncatedAtEveryBlock() throws {
        // Cut short anywhere, a file reads what lies before the cut.
        let file = Fixture.mailbox()
        for length in stride(from: 520, to: file.count, by: 64) {
            if let pst = try? PstFile(data: Data(file.prefix(length))) { _ = exhaust(pst) }
        }
    }

    @Test func rtfWithAnImpossibleCodepage() throws {
        // MsgKit 0.4.1 trapped on \ansicpg past 32 bits (found by the fuzzing); 0.4.2 reads such a body as it is.
        let rtf = Array("{\\rtf1\\ansi\\ansicpg99999999999 Hello \\'e9t\\'e9}".utf8)
        var stored: [UInt8] = []
        put32(&stored, UInt32(rtf.count + 12)); put32(&stored, UInt32(rtf.count)); put32(&stored, 0x414C_454D); put32(&stored, 0)
        stored += rtf

        var b = PstBuilder()
        var subs: [SubnodeEntry] = []
        var next: UInt32 = 0x3F
        let pc = b.propertyContext([.string(0x001A, "IPM.Note"), .string(0x0037, "RTF"), .binary(0x1009, stored)],
                                   subnodes: &subs, nextSubnode: &next)
        b.addNode(0x20_0024, data: b.addData(pc), sub: b.addSubnodes(subs))
        let file = try PstFile(data: Data(b.build()))
        let email = try file.message(PstNID(0x20_0024)).email()
        #expect(email.textBody?.contains("Hello") == true)
        _ = email.htmlBody
    }

    @Test func loopingStructures() throws {
        // A B-tree page whose entry points back at itself, the folder tree going round: each is walked once.
        var file = Fixture.mailbox()
        let root = Int(file[224]) | Int(file[225]) << 8 | Int(file[226]) << 16
        let pst0 = try PstFile(data: Data(file))
        let page = try pst0.ndb.page(pst0.ndb.header.nbtRoot, type: 0x81, level: nil)
        if page.level > 0 {
            set64(&file, root + 16, UInt64(root))
            set64(&file, root + 8, pst0.ndb.header.nbtRoot.bid)
            let pst = try PstFile(data: Data(file))
            _ = exhaust(pst)
            _ = try? pst.messageRevisions()
        }
    }
}

/// Random damage, seeded so that a failure can be replayed: bytes overwritten, bits flipped and numbers set to the
/// values that break parsers (0, 1, all ones, the largest positive), mostly where the file's structures are (pages,
/// blocks and their trailers, the header), and the file then read through. Set `PSTKIT_FUZZ_ITERATIONS` for a longer
/// run than the default.
@Suite struct FuzzTests {
    static let iterations = Int(ProcessInfo.processInfo.environment["PSTKIT_FUZZ_ITERATIONS"] ?? "") ?? 150

    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Offsets worth damaging: the header, every page and every block, start and trailer.
    static func targets(_ bytes: [UInt8]) -> [Int] {
        var out = Array(0..<min(564, bytes.count))
        guard let file = try? PstFile(data: Data(bytes)) else { return out }
        let ndb = file.ndb
        let pageSize = ndb.format.pageSize
        func page(_ ref: BlockRef) { out += (ref.offset..<min(ref.offset + pageSize, bytes.count)).map { $0 } }
        page(ndb.header.nbtRoot)
        page(ndb.header.bbtRoot)
        try? ndb.allBlocks { entry in
            let end = min(entry.offset + entry.size + ndb.format.blockTrailerSize + 64, bytes.count)
            out += Array(stride(from: entry.offset, to: end, by: 1))
            return out.count < 2_000_000
        }
        return out.filter { $0 < bytes.count }
    }

    static func damage(_ original: [UInt8], targets: [Int], rng: inout SplitMix) -> [UInt8] {
        var bytes = original
        let count = Int.random(in: 1...8, using: &rng)
        for _ in 0..<count {
            let offset = Bool.random(using: &rng) || targets.isEmpty ? Int.random(in: 0..<bytes.count, using: &rng)
                : targets.randomElement(using: &rng)!
            switch Int.random(in: 0..<5, using: &rng) {
            case 0: bytes[offset] = UInt8.random(in: 0...255, using: &rng)
            case 1: bytes[offset] ^= 1 << UInt8.random(in: 0..<8, using: &rng)
            case 2:
                let value: UInt32 = [0, 1, 0xFFFF_FFFF, 0x7FFF_FFFF, 0x8000, 0xFFFF].randomElement(using: &rng)!
                for i in 0..<4 where offset + i < bytes.count { bytes[offset + i] = UInt8((value >> (8 * UInt32(i))) & 0xFF) }
            case 3:
                // A small number, as counts and indexes are.
                bytes[offset] = UInt8.random(in: 0...20, using: &rng)
            default:
                // A run copied from elsewhere: a plausible structure in the wrong place.
                let from = Int.random(in: 0..<bytes.count, using: &rng)
                let length = min(Int.random(in: 1...64, using: &rng), bytes.count - max(from, offset))
                if length > 0 { bytes.replaceSubrange(offset..<offset + length, with: original[from..<from + length]) }
            }
        }
        return bytes
    }

    /// `PSTKIT_FUZZ_TRACE` names a folder to log each round to (the seed and round, before it's read), so a crash
    /// can be found; `PSTKIT_FUZZ_ONLY` ("seed:round") replays one round, and with `PSTKIT_FUZZ_DUMP` writes its file
    /// to that path instead of reading it.
    static func run(_ original: [UInt8], seed: UInt64, iterations: Int) {
        let environment = ProcessInfo.processInfo.environment
        let trace = environment["PSTKIT_FUZZ_TRACE"].map { folder -> FileHandle? in
            let url = URL(fileURLWithPath: folder).appendingPathComponent("fuzz-\(seed).log")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            return try? FileHandle(forWritingTo: url)
        } ?? nil
        let only = environment["PSTKIT_FUZZ_ONLY"].map { $0.split(separator: ":").compactMap { UInt64($0) } }
        let targets = targets(original)
        var rng = SplitMix(state: seed)
        for round in 0..<iterations {
            let bytes = damage(original, targets: targets, rng: &rng)
            if let only, only.count == 2, only[0] != seed || only[1] != UInt64(round) { continue }
            if only != nil, let dump = environment["PSTKIT_FUZZ_DUMP"] {
                try? Data(bytes).write(to: URL(fileURLWithPath: dump))   // the damaged file, to look into
                continue
            }
            if let trace {
                trace.write(Data("\(seed):\(round)\n".utf8))
                try? trace.synchronize()
            }
            guard let file = try? PstFile(data: Data(bytes)) else { continue }
            _ = exhaust(file)
            if let ids = try? file.messageRevisions(includeHidden: true) {
                for id in ids.prefix(20) { _ = try? file.message(id.nid).email(attachments: .withData) }
            }
        }
    }

    @Test(arguments: [(PstFormat.unicode, PstEncoding.none), (.unicode, .cyclic), (.ansi, .permute), (.ansi, .none)])
    func syntheticMailbox(_ variant: (PstFormat, PstEncoding)) {
        Self.run(Fixture.mailbox(format: variant.0, encoding: variant.1), seed: 0xC0FFEE ^ UInt64(variant.0.rawValue.utf8.count * 16 + variant.1.rawValue.utf8.count),
                 iterations: Self.iterations * 4)
    }

    @Test(.enabled(if: Samples.available),
          arguments: ["pstsdk-sample2.pst", "pstsdk-submessage.pst", "go-pst-32-bit.pst", "java-libpst-dist-list.pst"])
    func samples(_ name: String) throws {
        Self.run([UInt8](try Samples.bytes(name)), seed: UInt64(name.utf8.count) * 7919, iterations: Self.iterations)
    }

    @Test(.enabled(if: Samples.available))
    func outlook2013OST() throws {
        // A 16 MB file, so fewer rounds; its deflated blocks and 4 KB pages get the damage.
        Self.run([UInt8](try Samples.bytes("java-libpst-example-2013.ost")), seed: 2013, iterations: max(Self.iterations / 5, 10))
    }

    @Test(.enabled(if: Samples.available))
    func truncatedSamples() throws {
        for name in ["pstsdk-sample1.pst", "pstsdk-test_ansi.pst"] {
            let bytes = [UInt8](try Samples.bytes(name))
            var rng = SplitMix(state: 99)
            for _ in 0..<Self.iterations {
                let length = Int.random(in: 0..<bytes.count, using: &rng)
                if let file = try? PstFile(data: Data(bytes.prefix(length))) { _ = exhaust(file) }
            }
        }
    }
}
