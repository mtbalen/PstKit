import Foundation

enum Mbox {
    static func read(_ url: URL, limit: Int, _ deliver: (String, Data) throws -> Void) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var partialLine = Data()
        var message = Data()
        var start: Int64?
        var offset: Int64 = 0
        let from = Array("From ".utf8)

        func finish() throws {
            if let start {
                guard !message.isEmpty else { throw MailboxError.invalidMbox }
                try deliver("byte \(start)", message)
                message.removeAll(keepingCapacity: true)
            }
        }
        func line(_ bytes: Data) throws {
            defer { offset += Int64(bytes.count) }
            // mboxrd reserves unescaped "From " at the beginning of a line.
            if bytes.starts(with: from) {
                try finish()
                start = offset
                return
            }
            guard start != nil else { throw MailboxError.invalidMbox }
            let quoted = bytes.first == 62 && bytes.drop(while: { $0 == 62 }).starts(with: from)
            let payload = bytes.dropFirst(quoted ? 1 : 0)
            guard payload.count <= limit - message.count else { throw MailboxError.messageTooLarge }
            message.append(contentsOf: payload)
        }
        while let chunk = try file.read(upToCount: 65536), !chunk.isEmpty {
            try Task.checkCancellation()
            var tail = chunk[...]
            while let newline = tail.firstIndex(of: 10) {
                let part = tail[...newline]
                guard part.count <= limit - partialLine.count else { throw MailboxError.messageTooLarge }
                partialLine.append(contentsOf: part)
                try line(partialLine)
                partialLine.removeAll(keepingCapacity: true)
                tail = tail[tail.index(after: newline)...]
            }
            guard tail.count <= limit - partialLine.count else { throw MailboxError.messageTooLarge }
            partialLine.append(contentsOf: tail)
        }
        if !partialLine.isEmpty { try line(partialLine) }
        try finish()
    }
}
