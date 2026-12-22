import Foundation

/// Where a file's bytes come from. Real mailboxes run to many gigabytes, so a file is never read whole: pages and
/// blocks are fetched as they're wanted.
protocol ByteSource: Sendable {
    var size: Int { get }
    /// `count` bytes from `offset`, or `PstError.truncated` if the file ends first.
    func bytes(at offset: Int, count: Int) throws -> [UInt8]
}

/// A file mapped into memory: the system pages it in as it's read and drops it under pressure, so a 10 GB file costs
/// what's been touched recently, not 10 GB.
final class MappedSource: ByteSource, @unchecked Sendable {
    let data: Data
    var size: Int { data.count }

    init(_ data: Data) { self.data = data.startIndex == 0 ? data : Data(data) }

    func bytes(at offset: Int, count: Int) throws -> [UInt8] {
        guard offset >= 0, count >= 0, offset <= data.count, count <= data.count - offset else { throw PstError.truncated }
        return [UInt8](data[offset..<offset + count])
    }
}

/// A file read with `pread`, a range at a time. Slower than mapping by a system call a block, but a read that fails
/// (a network volume gone, an iCloud file that can't be downloaded) comes back as an error rather than a crash, which a
/// mapped page that can't be brought in would be.
final class RangedSource: ByteSource, @unchecked Sendable {
    let descriptor: Int32
    let size: Int

    init(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: url.path]) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        descriptor = fd
        size = Int(info.st_size)
    }

    deinit { close(descriptor) }

    func bytes(at offset: Int, count: Int) throws -> [UInt8] {
        guard offset >= 0, count >= 0, offset <= size, count <= size - offset else { throw PstError.truncated }
        var out = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let n = out.withUnsafeMutableBytes { buffer in
                pread(descriptor, buffer.baseAddress! + done, count - done, off_t(offset + done))
            }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw PstError.truncated }
            done += n
        }
        return out
    }
}

/// Little-endian numbers from a byte array, every read checked: a value that would run past the end throws rather
/// than traps, so damaged data can't bring the process down.
extension Array where Element == UInt8 {
    @inline(__always)
    func u8(_ offset: Int) throws -> UInt8 {
        guard offset >= 0, offset < count else { throw PstError.corrupt("a value outside its block") }
        return self[offset]
    }

    @inline(__always)
    func u16(_ offset: Int) throws -> UInt16 {
        guard offset >= 0, offset <= count - 2 else { throw PstError.corrupt("a value outside its block") }
        return UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }

    @inline(__always)
    func u32(_ offset: Int) throws -> UInt32 {
        guard offset >= 0, offset <= count - 4 else { throw PstError.corrupt("a value outside its block") }
        return UInt32(self[offset]) | UInt32(self[offset + 1]) << 8 | UInt32(self[offset + 2]) << 16
            | UInt32(self[offset + 3]) << 24
    }

    @inline(__always)
    func u64(_ offset: Int) throws -> UInt64 {
        UInt64(try u32(offset)) | UInt64(try u32(offset + 4)) << 32
    }

    /// `length` bytes from `offset`, checked.
    func slice(_ offset: Int, _ length: Int) throws -> [UInt8] {
        guard offset >= 0, length >= 0, offset <= count, length <= count - offset else {
            throw PstError.corrupt("a value outside its block")
        }
        return Array(self[offset..<offset + length])
    }
}

/// A file offset or size from the file, as an `Int`: one too big to be real (as only damage makes) is rejected rather
/// than trapping on the conversion.
@inline(__always)
func checkedInt(_ value: UInt64) throws -> Int {
    guard value <= UInt64(Int.max / 2) else { throw PstError.corrupt("an offset beyond any file") }
    return Int(value)
}
