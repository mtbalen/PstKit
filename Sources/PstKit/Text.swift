import Foundation

/// Decoding the text Outlook keeps. A small mirror of MsgKit's own (internal) `Text`, so that folder names, subjects
/// and attachment names read here without a round trip through MsgKit come out the same as MsgKit's.
enum Text {
    /// UTF-16 little-endian, trailing nulls trimmed; a lone half of a surrogate pair costs one character.
    static func utf16(_ bytes: [UInt8]) -> String {
        var units: [UInt16] = []
        units.reserveCapacity(bytes.count / 2)
        var index = 0
        while index + 1 < bytes.count {
            units.append(UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8)
            index += 2
        }
        while units.last == 0 { units.removeLast() }
        return String(decoding: units, as: UTF16.self)
    }

    /// 8-bit text in a Windows codepage, nulls trimmed; Windows-1252 when the codepage is unknown or the bytes don't fit
    /// it, as browsers do.
    static func decode(_ bytes: [UInt8], codepage: Int?) -> String {
        var trimmed = bytes[...]
        while trimmed.last == 0 { trimmed = trimmed.dropLast() }
        let data = Data(trimmed)
        if let encoding = encoding(ofCodepage: codepage), let text = String(data: data, encoding: encoding) { return text }
        return String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }

    static func encoding(ofCodepage codepage: Int?) -> String.Encoding? {
        guard let codepage, codepage > 0, codepage != 28591, codepage != 1200 else { return .windowsCP1252 }
        if codepage == 65001 { return .utf8 }
        let cf = CFStringConvertWindowsCodepageToEncoding(UInt32(codepage))
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }
}
