import Foundation

/// Why a file, or a part of one, couldn't be read. Each names the problem in plain words, so an indexer can log it and
/// move on to the next message.
public enum PstError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Not an Outlook data file at all: no `!BDN` signature.
    case notOutlookFile
    /// An Outlook data file of a version PstKit doesn't know (the NDB version in the header).
    case unsupportedVersion(Int)
    /// The file's contents are encrypted in a way that can't be undone without a key (Windows Information Protection),
    /// or with a method PstKit doesn't know.
    case encrypted(String)
    /// The file ends before something it points to.
    case truncated
    /// A structure that doesn't hold together: a page of the wrong type, a block whose trailer disagrees with its index
    /// entry, a heap that points outside itself.
    case corrupt(String)
    /// No node or block with this id.
    case notFound(String)
    /// Compressed data PstKit couldn't decompress and check (OST 2013's deflated blocks are checked against the size
    /// their trailer gives).
    case unsupportedCompression(String)
    /// Bigger than the limit given (a property, an attachment, a message read into memory).
    case tooLarge(Int)

    public var description: String {
        switch self {
        case .notOutlookFile: "not an Outlook data file (.pst or .ost)"
        case .unsupportedVersion(let v): "an Outlook data file of a version PstKit doesn't read (\(v))"
        case .encrypted(let why): "encrypted: \(why)"
        case .truncated: "the file ends before data it points to"
        case .corrupt(let why): "damaged: \(why)"
        case .notFound(let what): "not found: \(what)"
        case .unsupportedCompression(let why): "compressed in a way PstKit can't check: \(why)"
        case .tooLarge(let size): "larger than allowed (\(size) bytes)"
        }
    }
}
