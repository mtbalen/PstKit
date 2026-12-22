import Foundation

/// How a PST message becomes a `MsgMessage`: its properties are written out as a TNEF stream (MS-OXTNEF, the format of
/// `winmail.dat`) and read back with MsgKit's `TnefReader`.
///
/// Why the detour: MsgKit's code that turns MAPI properties into a message (senders resolved from the headers when the
/// address is an Exchange one, recipients by type, HTML decoded by its codepage, RTF decompressed, an appointment's
/// or contact's named properties) is internal to it, and TNEF is the public door into it that takes MAPI properties as
/// they are. A message from a PST then comes out exactly as the same message saved as a `.msg` would, with no second
/// copy of that logic to drift. The cost is one copy of the message's properties in memory, the size of the message.
struct TnefMessage {
    struct Property {
        var id: UInt16
        var type: UInt16
        var bytes: [UInt8]
    }

    var properties: [Property] = []
    var recipients: [[Property]] = []
    var attachments: [Attachment] = []

    struct Attachment {
        var properties: [Property]
        /// An attached Outlook item, as its own TNEF stream.
        var embedded: [UInt8]?
    }
}

enum TnefWriter {
    static let signature: [UInt8] = [0x78, 0x9F, 0x3E, 0x22]
    /// IID_IMessage, which TNEF puts before an attached message's own stream.
    static let iidMessage: [UInt8] = [0x07, 0x03, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00,
                                      0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46]

    /// The property types TNEF carries. Anything else (a server id, a restriction) is left out, as `TnefReader` stops
    /// at the first type it doesn't know.
    static func carries(_ type: UInt16) -> Bool {
        switch type & ~PropType.multiple {
        case PropType.int16, PropType.int32, PropType.float, PropType.double, PropType.currency, PropType.appTime,
             PropType.error, PropType.boolean, PropType.int64, PropType.systime, PropType.guid,
             PropType.string8, PropType.unicode, PropType.binary:
            return true
        case PropType.object:
            return type & PropType.multiple == 0
        default:
            return false
        }
    }

    static func stream(_ message: TnefMessage, names: NameMap) -> [UInt8] {
        var out = signature
        append16(&out, 0)   // the legacy key, unused
        attribute(&out, level: 1, id: 0x9003, propertyList(message.properties, names: names))
        if !message.recipients.isEmpty {
            var table: [UInt8] = []
            append32(&table, UInt32(message.recipients.count))
            for row in message.recipients { table += propertyList(row, names: names) }
            attribute(&out, level: 1, id: 0x9004, table)
        }
        for attachment in message.attachments {
            // attAttachRendData opens an attachment: its type, place and size in the body, none of which matter here.
            var render: [UInt8] = []
            append16(&render, 1)
            append32(&render, 0xFFFF_FFFF)
            append16(&render, 0); append16(&render, 0)
            append32(&render, 0)
            attribute(&out, level: 2, id: 0x9002, render)
            var properties = attachment.properties
            if let embedded = attachment.embedded {
                properties.append(.init(id: 0x3701, type: PropType.object, bytes: iidMessage + embedded))
            }
            attribute(&out, level: 2, id: 0x9005, propertyList(properties, names: names))
        }
        return out
    }

    private static func attribute(_ out: inout [UInt8], level: UInt8, id: UInt16, _ payload: [UInt8]) {
        out.append(level)
        append32(&out, UInt32(id) | 0x0006_0000)   // atpByte
        append32(&out, UInt32(payload.count))
        out += payload
        var sum: UInt32 = 0
        for byte in payload { sum &+= UInt32(byte) }
        append16(&out, UInt16(truncatingIfNeeded: sum))
    }

    /// A MAPI property list as TNEF writes one: a count, then each property's type, id (with its set and name, for a
    /// named one) and value, every value padded to four bytes.
    static func propertyList(_ properties: [TnefMessage.Property], names: NameMap) -> [UInt8] {
        var body: [UInt8] = []
        var count: UInt32 = 0
        for property in properties where carries(property.type) {
            var entry: [UInt8] = []
            append16(&entry, property.type)
            append16(&entry, property.id)
            if property.id >= 0x8000 {
                guard let name = names.entries[property.id] else { continue }   // a named id the map doesn't know
                entry += name.guid
                switch name.name {
                case .id(let number):
                    append32(&entry, 0)
                    append32(&entry, number)
                case .string(let utf16):
                    append32(&entry, 1)
                    let terminated = utf16 + [0, 0]
                    append32(&entry, UInt32(terminated.count))
                    padded(&entry, terminated)
                }
            }
            guard let value = values(property) else { continue }
            entry += value
            body += entry
            count += 1
        }
        var out: [UInt8] = []
        append32(&out, count)
        return out + body
    }

    /// A property's value or values, as TNEF lays them out after the tag.
    private static func values(_ property: TnefMessage.Property) -> [UInt8]? {
        let base = property.type & ~PropType.multiple
        let bytes = property.bytes
        var out: [UInt8] = []
        if property.type & PropType.multiple == 0 {
            if let size = PropType.fixedSize(base) {
                var value = Array(bytes.prefix(size))
                if value.count < size { value += [UInt8](repeating: 0, count: size - value.count) }
                padded(&out, value)
            } else {
                append32(&out, 1)
                append32(&out, UInt32(bytes.count))
                padded(&out, bytes)
            }
            return out
        }
        // A multi-valued property: a PST packs fixed-size values one after another, and gives variable ones a count
        // and an offset each before their bytes (MS-PST 2.3.3.4.2).
        if let size = PropType.fixedSize(base) {
            let count = bytes.count / size
            append32(&out, UInt32(count))
            for index in 0..<count { padded(&out, Array(bytes[index * size..<(index + 1) * size])) }
            return out
        }
        guard let count = try? bytes.u32(0), Int(count) <= (bytes.count - 4) / 4 else { return nil }
        var offsets: [Int] = []
        for index in 0..<Int(count) {
            guard let offset = try? bytes.u32(4 + index * 4) else { return nil }
            offsets.append(Int(offset))
        }
        append32(&out, count)
        for (index, start) in offsets.enumerated() {
            let end = index + 1 < offsets.count ? offsets[index + 1] : bytes.count
            guard start <= end, end <= bytes.count else { return nil }
            append32(&out, UInt32(end - start))
            padded(&out, Array(bytes[start..<end]))
        }
        return out
    }

    private static func padded(_ out: inout [UInt8], _ bytes: [UInt8]) {
        out += bytes
        let pad = (4 - bytes.count % 4) % 4
        if pad > 0 { out += [UInt8](repeating: 0, count: pad) }
    }

    static func append16(_ out: inout [UInt8], _ value: UInt16) {
        out.append(UInt8(value & 0xFF)); out.append(UInt8(value >> 8))
    }

    static func append32(_ out: inout [UInt8], _ value: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) { out.append(UInt8((value >> UInt32(shift)) & 0xFF)) }
    }
}
