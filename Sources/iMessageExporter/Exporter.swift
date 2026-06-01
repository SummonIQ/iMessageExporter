import Foundation
import UniformTypeIdentifiers

enum ExportFormat: String, CaseIterable, Hashable {
    case txt, csv, json, html

    var description: String {
        switch self {
        case .txt:  return "Human-readable transcript with day headers and timestamps."
        case .csv:  return "Spreadsheet-friendly. One row per message."
        case .json: return "Structured JSON — best for programmatic analysis."
        case .html: return "Styled bubbles that look like Messages. Easy to print or PDF."
        }
    }

    var utType: UTType {
        switch self {
        case .txt:  return .plainText
        case .csv:  return .commaSeparatedText
        case .json: return .json
        case .html: return .html
        }
    }
}

enum Exporter {

    static func render(messages: [Message], chat: Chat?, format: ExportFormat) -> String {
        switch format {
        case .txt:  return renderTXT(messages, chat: chat)
        case .csv:  return renderCSV(messages, chat: chat)
        case .json: return renderJSON(messages, chat: chat)
        case .html: return renderHTML(messages, chat: chat)
        }
    }

    // MARK: - TXT

    private static func renderTXT(_ msgs: [Message], chat: Chat?) -> String {
        let tsFmt = DateFormatter()
        tsFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        tsFmt.timeZone = TimeZone.current

        let dayFmt = DateFormatter()
        dayFmt.dateStyle = .full
        dayFmt.timeZone = TimeZone.current

        var out = ""
        if let c = chat {
            out += "Conversation: \(c.label)\n"
            if !c.participants.isEmpty {
                let parts = c.participants.map { p -> String in
                    if let n = p.contactName { return "\(n) <\(p.identifier)>" }
                    return p.identifier
                }.joined(separator: ", ")
                out += "Participants: \(parts)\n"
            }
            out += "Messages: \(msgs.count)\n"
            out += String(repeating: "-", count: 70) + "\n\n"
        }

        var lastDay = ""
        for m in msgs {
            let day = dayFmt.string(from: m.date)
            if day != lastDay {
                out += "\n=== \(day) ===\n\n"
                lastDay = day
            }
            let who: String
            if m.isFromMe { who = "Me" }
            else { who = m.senderDisplay ?? m.senderIdentifier ?? "?" }

            if m.itemType != 0 {
                out += "[\(tsFmt.string(from: m.date))] * \(systemEventText(m, sender: who))\n"
                continue
            }

            let prefix: String
            if m.associatedMessageType >= 2000 && m.associatedMessageType < 3000 {
                prefix = "\(who) \(reactionWord(m.associatedMessageType))"
            } else if m.associatedMessageType >= 3000 && m.associatedMessageType < 4000 {
                prefix = "\(who) removed a reaction"
            } else {
                prefix = who
            }

            let body = m.text.isEmpty
                ? (m.attachments.isEmpty ? "(no text)" : "[attachment]")
                : m.text
            out += "[\(tsFmt.string(from: m.date))] \(prefix): \(body)\n"

            if !m.attachments.isEmpty {
                out += "    (attachments: \(m.attachments.joined(separator: ", ")))\n"
            }
        }
        return out
    }

    // MARK: - CSV

    private static func renderCSV(_ msgs: [Message], chat: Chat?) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        var out = "datetime_iso,datetime_local,sender,sender_identifier,is_from_me,text,attachments,service,item_type,associated_message_type,message_rowid,guid\n"
        let local = DateFormatter()
        local.dateFormat = "yyyy-MM-dd HH:mm:ss"
        local.timeZone = TimeZone.current

        for m in msgs {
            let who = m.isFromMe ? "Me" : (m.senderDisplay ?? m.senderIdentifier ?? "")
            let cols = [
                iso.string(from: m.date),
                local.string(from: m.date),
                who,
                m.senderIdentifier ?? "",
                m.isFromMe ? "1" : "0",
                m.text.replacingOccurrences(of: "\r\n", with: " ")
                      .replacingOccurrences(of: "\n", with: " "),
                m.attachments.joined(separator: "; "),
                m.service,
                String(m.itemType),
                String(m.associatedMessageType),
                String(m.id),
                m.guid
            ]
            out += cols.map(csvEscape).joined(separator: ",") + "\n"
        }
        return out
    }

    private static func csvEscape(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }

    // MARK: - JSON

    private static func renderJSON(_ msgs: [Message], chat: Chat?) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        var items: [[String: Any]] = []
        items.reserveCapacity(msgs.count)
        for m in msgs {
            items.append([
                "rowid": m.id,
                "guid": m.guid,
                "datetime": iso.string(from: m.date),
                "unix_seconds": Int(m.date.timeIntervalSince1970),
                "sender_label": m.isFromMe ? "Me" : (m.senderDisplay ?? m.senderIdentifier ?? ""),
                "sender_identifier": m.senderIdentifier ?? "",
                "sender_contact_name": m.senderDisplay ?? "",
                "is_from_me": m.isFromMe,
                "text": m.text,
                "service": m.service,
                "item_type": m.itemType,
                "associated_message_type": m.associatedMessageType,
                "associated_message_guid": m.associatedMessageGUID ?? "",
                "attachments": m.attachments
            ])
        }

        var chatDict: [String: Any] = [:]
        if let c = chat {
            chatDict = [
                "id": c.id,
                "guid": c.guid,
                "chat_identifier": c.chatIdentifier,
                "display_name": c.displayName ?? "",
                "style": c.style,
                "is_group": c.isGroup,
                "label": c.label,
                "participants": c.participants.map {
                    ["identifier": $0.identifier, "contact_name": $0.contactName ?? ""]
                }
            ]
        }

        let root: [String: Any] = [
            "exported_at": iso.string(from: Date()),
            "chat": chatDict,
            "messages": items
        ]

        guard let data = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else {
            return "{}"
        }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    // MARK: - HTML

    private static func renderHTML(_ msgs: [Message], chat: Chat?) -> String {
        let tsFmt = DateFormatter()
        tsFmt.dateFormat = "MMM d, yyyy  h:mm a"
        let dayFmt = DateFormatter()
        dayFmt.dateStyle = .full

        var body = ""
        var lastDay = ""
        for m in msgs {
            let day = dayFmt.string(from: m.date)
            if day != lastDay {
                body += "<div class='day'>\(escape(day))</div>\n"
                lastDay = day
            }

            if m.itemType != 0 {
                let who = m.isFromMe ? "Me" : (m.senderDisplay ?? m.senderIdentifier ?? "")
                body += "<div class='system'>\(escape(systemEventText(m, sender: who)))</div>\n"
                continue
            }

            if m.associatedMessageType >= 2000 && m.associatedMessageType < 4000 {
                let who = m.isFromMe ? "Me" : (m.senderDisplay ?? m.senderIdentifier ?? "")
                let word = m.associatedMessageType < 3000
                    ? reactionWord(m.associatedMessageType)
                    : "removed a reaction"
                body += "<div class='reaction'>\(escape(who)) \(escape(word))</div>\n"
                continue
            }

            let who = m.isFromMe ? "me" : "them"
            let name = m.isFromMe ? "Me" : (m.senderDisplay ?? m.senderIdentifier ?? "?")
            let rawText = m.text.isEmpty
                ? (m.attachments.isEmpty ? "(empty)" : "[attachment]")
                : m.text
            let text = escape(rawText).replacingOccurrences(of: "\n", with: "<br>")
            var meta = escape(tsFmt.string(from: m.date))
            if !m.attachments.isEmpty {
                let s = m.attachments.count == 1 ? "" : "s"
                meta = "📎 \(m.attachments.count) attachment\(s) · " + meta
            }
            body += """
            <div class="msg \(who)">
              <div class="who">\(escape(name))</div>
              <div class="bubble">\(text)</div>
              <div class="ts">\(meta)</div>
            </div>

            """
        }

        let title = escape(chat?.label ?? "Conversation")
        let subtitle: String = {
            guard let c = chat else { return "" }
            return escape("\(c.participants.count) participant\(c.participants.count == 1 ? "" : "s") · \(msgs.count) messages")
        }()

        return """
        <!DOCTYPE html>
        <html lang="en"><head>
        <meta charset="utf-8">
        <title>\(title)</title>
        <style>
        :root { color-scheme: light dark; }
        body {
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
            max-width: 780px; margin: 40px auto; padding: 0 20px;
            background: #ffffff; color: #111;
        }
        @media (prefers-color-scheme: dark) {
            body { background: #1c1c1e; color: #f2f2f7; }
            .msg.them .bubble { background: #3a3a3c; color: #f2f2f7; }
            .day, .ts, .who, .system, .reaction { color: #8e8e93; }
        }
        header { border-bottom: 1px solid #e5e5ea; padding-bottom: 14px; margin-bottom: 24px; }
        header h1 { font-size: 22px; margin: 0 0 4px; }
        header .sub { font-size: 13px; color: #8e8e93; }
        .day { text-align: center; color: #8e8e93; font-size: 12px; font-weight: 500; margin: 28px 0 10px; }
        .system, .reaction { text-align: center; font-size: 12px; font-style: italic; color: #8e8e93; margin: 8px 0; }
        .msg { margin: 6px 0; display: flex; flex-direction: column; }
        .msg.me { align-items: flex-end; }
        .msg.them { align-items: flex-start; }
        .who { font-size: 11px; color: #8e8e93; margin: 0 10px 2px; }
        .msg.me .who { display: none; }
        .bubble {
            padding: 9px 14px; border-radius: 20px; max-width: 72%;
            white-space: pre-wrap; word-wrap: break-word; font-size: 15px; line-height: 1.35;
        }
        .msg.me .bubble { background: #007aff; color: #fff; }
        .msg.them .bubble { background: #e5e5ea; color: #000; }
        .ts { font-size: 10px; color: #8e8e93; margin: 3px 10px; }
        </style>
        </head><body>
        <header>
            <h1>\(title)</h1>
            <div class="sub">\(subtitle)</div>
        </header>
        \(body)
        </body></html>
        """
    }

    // MARK: - Shared helpers

    private static func reactionWord(_ type: Int) -> String {
        switch type {
        case 2000: return "loved"
        case 2001: return "liked"
        case 2002: return "disliked"
        case 2003: return "laughed at"
        case 2004: return "emphasized"
        case 2005: return "questioned"
        default:   return "reacted to"
        }
    }

    private static func systemEventText(_ m: Message, sender: String) -> String {
        switch m.itemType {
        case 1: return "participant change"
        case 2: return "chat renamed"
        case 3: return "\(sender) left the chat"
        case 4: return "shared location"
        case 5: return "audio message was kept"
        case 6: return "photos shared"
        default: return "system event"
        }
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
         .replacingOccurrences(of: "'", with: "&#39;")
    }
}
