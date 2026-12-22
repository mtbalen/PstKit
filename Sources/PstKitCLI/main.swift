import Foundation
import MsgKit
import PstKit

/// `pstkit`: look inside an Outlook data file from the command line.
let usage = """
usage: pstkit <command> <file> [arguments]

  folders <file>                       the folder tree, with each folder's message count
  list <file> [folder-id]              messages: id, date, sender, subject (one folder, or all)
  message <file> <id>[/<n>...]         one message as JSON; /<n> follows attached items by index
  attachment <file> <id>[/<n>...] <index> <out>
                                       write an attachment's bytes to <out>
  stats <file> [--quick] [--failures]  counts, speed and failures; every message read unless --quick
  --ranged (any command)               read with pread rather than mapping the file
  folder ids, message ids and paths are as `folders` and `list` print them.
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 2 else { fail(usage) }
let command = arguments[0]
let url = URL(fileURLWithPath: arguments[1])

let file: PstFile
let opening = Date()
do {
    file = try PstFile(contentsOf: url, access: arguments.contains("--ranged") ? .ranged : .automatic)
} catch { fail("\(url.lastPathComponent): \(error)") }
let openTime = Date().timeIntervalSince(opening)

let iso = ISO8601DateFormatter()

func json(_ value: Any) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys,
                                                                             .withoutEscapingSlashes])) ?? Data()
    return String(decoding: data, as: UTF8.self)
}

func address(_ a: MsgAddress?) -> Any {
    guard let a else { return NSNull() }
    var out: [String: Any] = ["name": a.name]
    if let email = a.email { out["email"] = email }
    if let type = a.addressType { out["type"] = type }
    if let raw = a.rawAddress, raw != a.email { out["address"] = raw }
    return out
}

func describe(_ email: MsgMessage, _ message: PstMessage?) -> [String: Any] {
    var out: [String: Any] = ["subject": email.subject]
    if let message {
        out["nid"] = message.nid.description
        if let folder = message.folder { out["folder"] = folder.description }
        if let revision = message.revision { out["revision"] = revision }
        if let index = message.conversationIndex { out["conversationIndex"] = index.map { String(format: "%02x", $0) }.joined() }
        if !message.warnings.isEmpty { out["warnings"] = message.warnings }
    }
    out["messageClass"] = email.messageClass ?? NSNull()
    out["from"] = address(email.sender)
    if let representing = email.sentRepresenting, representing != email.sender { out["sentRepresenting"] = address(representing) }
    out["recipients"] = email.recipients.map { r -> [String: Any] in
        let kind: String = switch r.kind {
        case .to: "to"
        case .cc: "cc"
        case .bcc: "bcc"
        case .other(let n): "type \(n)"
        }
        return ["kind": kind, "address": address(r.address)]
    }
    out["sent"] = email.sentDate.map(iso.string) ?? NSNull()
    out["received"] = email.receivedDate.map(iso.string) ?? NSNull()
    out["messageID"] = email.messageID ?? NSNull()
    out["inReplyTo"] = email.inReplyTo ?? NSNull()
    if let references = email.references { out["references"] = references }
    if let headers = email.transportHeaders { out["headers"] = headers }
    out["body"] = email.textBody ?? NSNull()
    if let html = email.html { out["html"] = html } else if email.rtf != nil, let html = email.htmlBody { out["htmlFromRTF"] = html }
    if let rtf = email.rtf { out["rtfBytes"] = rtf.count }
    if !email.categories.isEmpty { out["categories"] = email.categories }
    if let a = email.appointment {
        out["appointment"] = ["start": a.start.map(iso.string) as Any, "end": a.end.map(iso.string) as Any,
                              "location": a.location as Any] as [String: Any]
    }
    out["attachments"] = email.attachments.enumerated().map { index, a -> [String: Any] in
        var item: [String: Any] = ["index": index, "name": a.fileName ?? NSNull(), "inline": a.isInline]
        if let type = a.mimeType { item["mimeType"] = type }
        if let method = a.method { item["method"] = method }
        if let cid = a.contentID { item["contentID"] = cid }
        if let pst = message?.attachments.first(where: { $0.index == index }),
           let size = try? pst.dataSize() { item["size"] = size }
        if let inner = a.message {
            let innerPst = (try? message?.attachments.first { $0.index == index }?.embeddedMessage()) ?? nil
            item["message"] = describe(inner, innerPst)
        }
        return item
    }
    return out
}

switch command {
case "folders":
    print("\(file.displayName ?? url.lastPathComponent)  [\(file.kind.rawValue.uppercased()), \(file.format), "
          + "encoding \(file.encoding.rawValue)]")
    let tree = try file.folderTree { nid, error in print("  ! folder \(nid): \(error)") }
    for (path, folder) in tree {
        let count = (try? folder.messageIDs().count).map(String.init) ?? "?"
        let indent = String(repeating: "  ", count: path.count)
        print("\(indent)\(folder.name)  (\(count) messages, id \(folder.nid))")
    }

case "list":
    let folders: [(path: [String], folder: PstFolder)]
    if arguments.count >= 3, let nid = PstNID(arguments[2]) {
        folders = [([], try file.folder(nid))]
    } else {
        folders = try file.folderTree()
    }
    for (path, folder) in folders {
        for (nid, result) in try folder.messages() {
            let location = (path.isEmpty ? [folder.name] : path).joined(separator: "/")
            switch result {
            case .success(let message):
                let date = (message.sentDate ?? message.receivedDate).map(iso.string) ?? "-"
                print("\(nid)\t\(location)\t\(date)\t\(message.subject)")
            case .failure(let error):
                print("\(nid)\t\(location)\t! \(error)")
            }
        }
    }

case "message":
    guard arguments.count >= 3 else { fail(usage) }
    do {
        let message = try file.message(path: arguments[2])
        print(json(describe(try message.email(), message)))
    } catch { fail("\(arguments[2]): \(error)") }

case "attachment":
    guard arguments.count >= 5, let index = Int(arguments[3]) else { fail(usage) }
    do {
        let message = try file.message(path: arguments[2])
        guard message.attachments.indices.contains(index) else { fail("no attachment \(index)") }
        let attachment = message.attachments[index]
        guard attachment.hasData else {
            fail(attachment.isMessage ? "attachment \(index) is an attached item: try `message \(arguments[2])/\(index)`"
                 : "attachment \(index) holds no bytes (a link, or missing)")
        }
        try attachment.write(to: URL(fileURLWithPath: arguments[4]))
        print("wrote \(attachment.fileName ?? "attachment") to \(arguments[4])")
    } catch { fail("\(error)") }

case "stats":
    let quick = arguments.contains("--quick"), showFailures = arguments.contains("--failures")
    let start = Date()
    var folderFailures: [String] = []
    let tree = try file.folderTree { nid, error in folderFailures.append("folder \(nid): \(error)") }
    var messages = 0, failures: [String] = [], attachments = 0, attachmentBytes = 0, embedded = 0, warnings = 0
    var hidden = 0
    func read(_ message: PstMessage, depth: Int) throws {
        let email = try message.email()
        _ = email.textBody
        warnings += message.warnings.count
        for attachment in message.attachments {
            attachments += 1
            if attachment.isMessage {
                embedded += 1
                do { try read(try attachment.embeddedMessage(), depth: depth + 1) } catch {
                    failures.append("\(message.nid)/\(attachment.index): \(error)")
                }
            } else if attachment.hasData {
                do { try attachment.stream { attachmentBytes += $0.count } } catch {
                    failures.append("\(message.nid) attachment \(attachment.index): \(error)")
                }
            }
        }
    }
    for (_, folder) in tree {
        hidden += (try? folder.messageIDs(hidden: true).count) ?? 0
        guard let list = try? folder.messages() else {
            failures.append("folder \(folder.nid): contents table unreadable")
            continue
        }
        for (nid, result) in list {
            messages += 1
            if quick { if case .failure(let error) = result { failures.append("\(nid): \(error)") }; continue }
            do { try read(try result.get(), depth: 0) } catch { failures.append("\(nid): \(error)") }
        }
    }
    let elapsed = Date().timeIntervalSince(start)
    let listing = Date()
    let nodes = try file.messageRevisions()
    let listTime = Date().timeIntervalSince(listing)
    print("""
    file:          \(url.lastPathComponent) (\(file.fileSize) bytes)
    store:         \(file.displayName ?? "-")
    format:        \(file.kind.rawValue.uppercased()), \(file.format), version \(file.version), encoding \(file.encoding.rawValue)
    folders:       \(tree.count)
    messages:      \(messages) in folders (\(nodes.count) message nodes in the file, \(hidden) hidden items)
    attachments:   \(attachments) (\(embedded) attached items, \(attachmentBytes) bytes of files)
    failures:      \(failures.count + folderFailures.count)
    warnings:      \(warnings)
    time:          \(String(format: "%.2f", elapsed)) s (\(String(format: "%.0f", Double(messages) / max(elapsed, 0.0001))) messages/s), \(quick ? "listed only" : "every message read")
    opening:       \(String(format: "%.1f", openTime * 1000)) ms; revisions of every message node: \(String(format: "%.1f", listTime * 1000)) ms
    """)
    if showFailures { for line in folderFailures + failures { print("  ! \(line)") } }

default:
    fail(usage)
}
