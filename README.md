# PstKit

Outlook's data files read in Swift: `.pst` and `.ost`, every message given back as MsgKit's `MsgMessage`, the same as
the message saved as a `.msg` would give. Read-only, built from Microsoft's open specification
[MS-PST](https://learn.microsoft.com/openspecs/office_file_formats/ms-pst/), so that each message and attachment in a
mailbox can be read as an email of its own.

- **Every format Outlook has written**: ANSI (Outlook 97–2002, 32-bit), Unicode (2003 on), and Outlook 2013's OST with
  4 KB pages and deflated blocks. Compressible and high encryption are both undone (neither takes a key).
- **The node database**: the header, the node and block B-trees, data blocks, XBLOCKs and XXBLOCKs, subnodes, each
  block checked against its trailer.
- **The lists and tables**: heaps on nodes, B-trees on heaps, property contexts and table contexts, and the map of
  named properties.
- **Messages**: the folder tree, each folder's messages, and each message's subject, sender, recipients by type, dates
  sent and received, plain, HTML and RTF (LZFu) bodies, message class, internet headers, conversation index,
  Message-ID and In-Reply-To, categories, and a meeting's, task's or contact's details. Attachments by value with
  their names, types and sizes, attached messages as messages of their own, at any depth up to ten.
- **Reads only what's wanted.** The file is mapped (or read range by range, for a file on a network volume or in
  iCloud Drive), never loaded whole; opening it reads the header and the named-property map; folders, messages and
  attachments are read as they're asked for, and an attachment's bytes stream out block by block.
- **Stable ids.** Every message has a node id that stays the same while the message stays in the file, so it can be
  cited and found again: `mailbox.pst › Inbox › 2097188`. A revision, from the node B-tree alone, says when it changed.
- **Damaged files** fail with a typed `PstError` (not an Outlook file, an unknown version, encrypted, truncated,
  damaged), and a message that can't be read doesn't stop the rest. The parsers are fuzzed with damaged and truncated
  files.

The library targets macOS 14 or later and iOS 16 or later. Depends on [MsgKit](https://github.com/mtbalen/MsgKit) 0.4.2, whose message
model PstKit fills.

## Using it

```swift
// Package.swift
.package(url: "https://github.com/mtbalen/PstKit", from: "0.1.3")
```

```swift
import PstKit

let file = try PstFile(contentsOf: url)              // .pst or .ost
print(file.displayName ?? "", file.format, file.kind)

for (path, folder) in try file.folderTree() {        // the folders Outlook shows, depth first
    print(path.joined(separator: "/"), folder.contentCount ?? 0)
    for (nid, result) in try folder.messages() {     // read one at a time
        guard case .success(let message) = result else { print("can't read", nid); continue }
        let email = try message.email()               // a MsgMessage
        print(nid, email.sentDate ?? "", email.sender?.formatted ?? "", email.subject)

        for attachment in message.attachments {
            if attachment.isMessage {
                let forwarded = try attachment.embeddedMessage().email()
                print("  attached email:", forwarded.subject)
            } else if attachment.hasData {
                try attachment.write(to: folderURL.appendingPathComponent(attachment.fileName ?? "attachment"))
            }
        }
    }
}

// Later, the same message again by its id, or an attached item by its path.
let again = try file.message(PstNID(2_097_188))
let attached = try file.message(path: "2097188/0")

// What changed since last time, without opening a message.
for entry in try file.messageRevisions() where stored[entry.nid] != entry.revision { reindex(entry.nid) }
```

`message.email()` leaves attachments' bytes in the file (their names, types and content ids come back);
`email(attachments: .withData)` reads them too. `attachment.stream { chunk in ... }` copies one out in constant
memory, whatever its size.

## The command line

```
swift build -c release --scratch-path ~/Library/Developer/PstKit/.build
pstkit folders mailbox.pst                       # the folder tree with counts
pstkit list mailbox.pst [folder-id]              # id, date and subject of each message
pstkit message mailbox.pst 2097188               # one message as JSON (2097188/0 for its first attached item)
pstkit attachment mailbox.pst 2097188 0 out.pdf  # an attachment's bytes
pstkit stats mailbox.pst [--quick] [--failures]  # counts, speed and failures, every message read
                                                 # --ranged with any command: pread rather than mapping
```

## How it fits together

`NDB.swift` is the node database (pages, blocks, data trees, subnodes, decoding and decompression), `LTP.swift` the
heaps, B-trees and property and table contexts on top of it, and `PstFile`, `PstFolder` and `PstMessage` the
messaging layer. A message becomes a `MsgMessage` by way of TNEF (`TnefBridge.swift`): its properties are written
out as a `winmail.dat` stream and read back with MsgKit's public `TnefReader`, so that MsgKit's handling of senders,
recipients, codepages, RTF and named properties applies unchanged, with no second copy of it here. `Text.swift`
mirrors a few lines of MsgKit's internal text decoding, for folder and attachment names read without MsgKit.

`MailboxReader` reads `.mbox` files and, through PstKit, `.pst` and `.ost`, giving each message
with its location.

The tests build their own mailboxes in code. A second set reads public sample files from other open-source PST
projects; it's skipped unless `PSTKIT_SAMPLES` names a folder holding them.

## Licence

MIT. See [LICENSE](LICENSE).
