import Foundation
import SQLite3
import AppKit

// MARK: - Models

struct Handle: Identifiable, Hashable {
    let id: Int64
    let identifier: String       // phone number or email
    let contactName: String?     // resolved via Contacts, if any
    var display: String { contactName ?? identifier }
}

struct Chat: Identifiable, Hashable {
    let id: Int64
    let guid: String
    let chatIdentifier: String
    let displayName: String?
    let style: Int               // 45 = 1:1, 43 = group
    let lastMessageDate: Int64
    let messageCount: Int
    let participants: [Handle]

    var label: String {
        if let d = displayName, !d.isEmpty { return d }
        if participants.isEmpty { return chatIdentifier }
        if participants.count == 1 { return participants[0].display }
        let names = participants.prefix(3).map { $0.display }.joined(separator: ", ")
        return participants.count > 3 ? "\(names) +\(participants.count - 3)" : names
    }

    var subtitle: String {
        if participants.count <= 1 {
            return participants.first?.identifier ?? chatIdentifier
        }
        return "\(participants.count) participants · \(messageCount) messages"
    }

    var isGroup: Bool { style == 43 || participants.count > 1 }
}

struct Message: Identifiable, Hashable {
    let id: Int64
    let guid: String
    let text: String
    let date: Date
    let isFromMe: Bool
    let handleID: Int64
    let senderIdentifier: String?
    let senderDisplay: String?
    let service: String
    let itemType: Int
    let associatedMessageType: Int
    let associatedMessageGUID: String?
    let attachments: [String]
}

// MARK: - Store

@MainActor
final class ChatStore: ObservableObject {
    @Published var chats: [Chat] = []
    @Published var error: String? = nil
    @Published var loading = false

    private var db: OpaquePointer? = nil
    private let dbPath = (NSString(string: "~/Library/Messages/chat.db").expandingTildeInPath)
    private var contactNames: [String: String] = [:]

    deinit {
        if let db = db { sqlite3_close(db) }
    }

    // MARK: Public API

    func loadChats() async {
        loading = true
        error = nil
        defer { loading = false }

        do {
            try openDatabase()
            loadContacts()
            let list = try queryChats()
            self.chats = list.sorted { $0.lastMessageDate > $1.lastMessageDate }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func loadMessages(chatID: Int64, includeReactions: Bool) async throws -> [Message] {
        try openDatabase()
        return try await queryMessages(chatID: chatID, includeReactions: includeReactions)
    }

    // MARK: Database

    private func openDatabase() throws {
        if db != nil { return }
        var h: OpaquePointer?
        let rc = sqlite3_open_v2(dbPath, &h, SQLITE_OPEN_READONLY, nil)
        if rc != SQLITE_OK {
            let msg = h.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            if let h { sqlite3_close(h) }
            throw NSError(domain: "ChatDB", code: Int(rc), userInfo: [
                NSLocalizedDescriptionKey:
                    "Can't open chat.db at \(dbPath).\n\n" +
                    "SQLite says: \(msg)\n\n" +
                    "This almost always means you need Full Disk Access granted to the app (or Terminal if running via `swift run`)."
            ])
        }
        db = h
    }

    // MARK: Contacts resolution

    private func loadContacts() {
        // Use AppleScript via /usr/bin/osascript for Contacts enumeration.
        // This requires the user to grant Contacts access to the app the first time it runs.
        let script = """
        try
            set output to ""
            tell application "Contacts"
                repeat with p in people
                    try
                        set pName to name of p
                        repeat with ph in phones of p
                            set output to output & (value of ph) & tab & pName & linefeed
                        end repeat
                        repeat with em in emails of p
                            set output to output & (value of em) & tab & pName & linefeed
                        end repeat
                    end try
                end repeat
            end tell
            return output
        on error errMsg
            return ""
        end try
        """

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", script]
        let outPipe = Pipe()
        let errPipe = Pipe()
        task.standardOutput = outPipe
        task.standardError = errPipe

        do {
            try task.run()
            task.waitUntilExit()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            guard let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                let raw = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                let name = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty, !name.isEmpty else { continue }
                register(identifier: raw, name: name)
            }
        } catch {
            // Contacts access is optional — ignore
        }
    }

    private func register(identifier: String, name: String) {
        contactNames[identifier] = name
        let digits = identifier.filter { $0.isNumber || $0 == "+" }
        if !digits.isEmpty {
            contactNames[digits] = name
            if digits.hasPrefix("+") {
                contactNames[String(digits.dropFirst())] = name
            }
            if digits.hasPrefix("+1") {
                contactNames[String(digits.dropFirst(2))] = name
            }
            if digits.count == 10 {
                contactNames["+1" + digits] = name
            }
        }
        contactNames[identifier.lowercased()] = name
    }

    fileprivate func resolveName(_ identifier: String) -> String? {
        if let n = contactNames[identifier] { return n }
        if let n = contactNames[identifier.lowercased()] { return n }
        let digits = identifier.filter { $0.isNumber || $0 == "+" }
        if let n = contactNames[digits] { return n }
        if digits.hasPrefix("+"), let n = contactNames[String(digits.dropFirst())] { return n }
        if digits.hasPrefix("+1"), let n = contactNames[String(digits.dropFirst(2))] { return n }
        if !digits.hasPrefix("+"), digits.count == 10, let n = contactNames["+1" + digits] { return n }
        return nil
    }

    // MARK: Query: chats

    private func queryChats() throws -> [Chat] {
        guard self.db != nil else { return [] }

        // 1) All handles
        var handles: [Int64: Handle] = [:]
        try prepareAndStep(sql: "SELECT ROWID, id FROM handle") { stmt in
            let id = sqlite3_column_int64(stmt, 0)
            let identifier = columnText(stmt, 1) ?? ""
            handles[id] = Handle(id: id, identifier: identifier, contactName: resolveName(identifier))
        }

        // 2) Chats with message stats
        var chats: [Chat] = []
        let sql = """
        SELECT c.ROWID, c.guid, c.chat_identifier, c.display_name, c.style,
               COALESCE(MAX(m.date), 0) AS last_date,
               COUNT(m.ROWID) AS msg_count
        FROM chat c
        LEFT JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
        LEFT JOIN message m ON m.ROWID = cmj.message_id
        GROUP BY c.ROWID
        """
        var chatParticipants: [Int64: [Int64]] = [:]

        try prepareAndStep(sql: "SELECT chat_id, handle_id FROM chat_handle_join") { stmt in
            let cid = sqlite3_column_int64(stmt, 0)
            let hid = sqlite3_column_int64(stmt, 1)
            chatParticipants[cid, default: []].append(hid)
        }

        try prepareAndStep(sql: sql) { stmt in
            let cid = sqlite3_column_int64(stmt, 0)
            let guid = columnText(stmt, 1) ?? ""
            let ident = columnText(stmt, 2) ?? ""
            let name = columnText(stmt, 3)
            let style = Int(sqlite3_column_int(stmt, 4))
            let lastDate = sqlite3_column_int64(stmt, 5)
            let count = Int(sqlite3_column_int(stmt, 6))
            let parts = (chatParticipants[cid] ?? []).compactMap { handles[$0] }
            chats.append(Chat(
                id: cid, guid: guid, chatIdentifier: ident,
                displayName: (name?.isEmpty == false ? name : nil),
                style: style,
                lastMessageDate: lastDate,
                messageCount: count,
                participants: parts
            ))
        }

        return chats
    }

    // MARK: Query: messages

    nonisolated private func queryMessages(chatID: Int64, includeReactions: Bool) async throws -> [Message] {
        // Capture required state from main actor. OpaquePointer isn't Sendable in
        // Swift 6, so wrap it in a local @unchecked-Sendable box.
        struct DBHandle: @unchecked Sendable { let ptr: OpaquePointer? }
        let box: DBHandle = await MainActor.run { DBHandle(ptr: self.db) }
        let names: [String: String] = await MainActor.run { self.contactNames }
        guard let db = box.ptr else { return [] }

        let reactionFilter = includeReactions ? "" : "AND COALESCE(m.associated_message_type, 0) = 0"
        let sql = """
        SELECT m.ROWID, m.guid,
               COALESCE(m.text, '') AS text,
               m.attributedBody,
               m.date,
               m.is_from_me,
               COALESCE(m.handle_id, 0),
               h.id AS sender_id,
               COALESCE(m.service, 'iMessage'),
               COALESCE(m.item_type, 0),
               COALESCE(m.associated_message_type, 0),
               m.associated_message_guid
        FROM message m
        JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        WHERE cmj.chat_id = ? \(reactionFilter)
        ORDER BY m.date ASC
        """

        var messages: [Message] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw sqliteError(db)
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, chatID)

        while sqlite3_step(stmt) == SQLITE_ROW {
            let rowid = sqlite3_column_int64(stmt, 0)
            let guid = cString(stmt, 1) ?? ""
            var text = cString(stmt, 2) ?? ""

            if text.isEmpty, sqlite3_column_type(stmt, 3) == SQLITE_BLOB {
                let size = sqlite3_column_bytes(stmt, 3)
                if size > 0, let raw = sqlite3_column_blob(stmt, 3) {
                    let data = Data(bytes: raw, count: Int(size))
                    if let decoded = AttributedBodyDecoder.decode(data) {
                        text = decoded
                    }
                }
            }

            let rawDate = sqlite3_column_int64(stmt, 4)
            let date = dateFromAppleTimestamp(rawDate)
            let isFromMe = sqlite3_column_int(stmt, 5) == 1
            let handleID = sqlite3_column_int64(stmt, 6)
            let senderID = cString(stmt, 7)
            let service = cString(stmt, 8) ?? "iMessage"
            let itemType = Int(sqlite3_column_int(stmt, 9))
            let assocType = Int(sqlite3_column_int(stmt, 10))
            let assocGUID = cString(stmt, 11)
            let senderDisplay = senderID.flatMap { ident -> String? in
                ChatStore.lookupName(ident, in: names)
            }

            messages.append(Message(
                id: rowid, guid: guid, text: text, date: date,
                isFromMe: isFromMe, handleID: handleID,
                senderIdentifier: senderID, senderDisplay: senderDisplay,
                service: service, itemType: itemType,
                associatedMessageType: assocType,
                associatedMessageGUID: assocGUID,
                attachments: []
            ))
        }

        // Attachments
        let attSQL = """
        SELECT maj.message_id, a.filename, a.transfer_name
        FROM message_attachment_join maj
        JOIN attachment a ON a.ROWID = maj.attachment_id
        WHERE maj.message_id IN (
            SELECT cmj.message_id FROM chat_message_join cmj WHERE cmj.chat_id = ?
        )
        """
        var attMap: [Int64: [String]] = [:]
        var aStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, attSQL, -1, &aStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(aStmt) }
            sqlite3_bind_int64(aStmt, 1, chatID)
            while sqlite3_step(aStmt) == SQLITE_ROW {
                let mid = sqlite3_column_int64(aStmt, 0)
                var name = cString(aStmt, 2) ?? ""
                if name.isEmpty {
                    name = cString(aStmt, 1) ?? ""
                    name = (name as NSString).lastPathComponent
                }
                if !name.isEmpty { attMap[mid, default: []].append(name) }
            }
        }

        if !attMap.isEmpty {
            messages = messages.map { m in
                guard let atts = attMap[m.id], !atts.isEmpty else { return m }
                return Message(
                    id: m.id, guid: m.guid, text: m.text, date: m.date,
                    isFromMe: m.isFromMe, handleID: m.handleID,
                    senderIdentifier: m.senderIdentifier, senderDisplay: m.senderDisplay,
                    service: m.service, itemType: m.itemType,
                    associatedMessageType: m.associatedMessageType,
                    associatedMessageGUID: m.associatedMessageGUID,
                    attachments: atts
                )
            }
        }

        return messages
    }

    // MARK: Helpers

    nonisolated private static func lookupName(_ identifier: String, in names: [String: String]) -> String? {
        if let n = names[identifier] { return n }
        if let n = names[identifier.lowercased()] { return n }
        let digits = identifier.filter { $0.isNumber || $0 == "+" }
        if let n = names[digits] { return n }
        if digits.hasPrefix("+"), let n = names[String(digits.dropFirst())] { return n }
        if digits.hasPrefix("+1"), let n = names[String(digits.dropFirst(2))] { return n }
        return nil
    }

    private func prepareAndStep(sql: String, row: (OpaquePointer?) -> Void) throws {
        guard let db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw sqliteError(db)
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW { row(stmt) }
    }
}

// MARK: - SQLite utils (file-scope)

private func columnText(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
    guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
          let p = sqlite3_column_text(stmt, idx) else { return nil }
    return String(cString: p)
}

fileprivate func cString(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
    columnText(stmt, idx)
}

private func sqliteError(_ db: OpaquePointer) -> NSError {
    let msg = String(cString: sqlite3_errmsg(db))
    return NSError(domain: "ChatDB", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
}

// Cocoa/Mac epoch = 2001-01-01 UTC. chat.db uses nanoseconds on newer OS versions,
// seconds on older — detect by magnitude.
private let cocoaEpoch = Date(timeIntervalSince1970: 978_307_200)

func dateFromAppleTimestamp(_ raw: Int64) -> Date {
    guard raw > 0 else { return cocoaEpoch }
    let seconds: Double = raw > 1_000_000_000_000
        ? Double(raw) / 1_000_000_000.0
        : Double(raw)
    return cocoaEpoch.addingTimeInterval(seconds)
}
