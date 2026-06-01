import Foundation
import ObjectiveC

/// Decodes the `attributedBody` BLOB from chat.db. On modern macOS this stores
/// the message text as an NSAttributedString inside an NSArchiver (typedstream)
/// blob — not NSKeyedArchiver.
///
/// Strategy:
///   1. Try NSUnarchiver (deprecated but still present in the macOS runtime)
///      via the Objective-C runtime to avoid Swift availability warnings.
///   2. Fall back to a byte-level scan that locates the NSString class marker
///      and extracts the next length-prefixed UTF-8 string.
enum AttributedBodyDecoder {

    static func decode(_ data: Data) -> String? {
        guard data.count > 16 else { return nil }
        if let s = decodeViaNSUnarchiver(data) { return s }
        return extractFromTypedstream(data)
    }

    // MARK: - NSUnarchiver via runtime

    private static func decodeViaNSUnarchiver(_ data: Data) -> String? {
        guard let cls = NSClassFromString("NSUnarchiver") as? NSObject.Type else {
            return nil
        }
        let sel = NSSelectorFromString("unarchiveObjectWithData:")
        guard cls.responds(to: sel) else { return nil }

        // Run via performSelector to avoid Swift seeing the deprecation.
        let unmanaged = (cls as AnyObject).perform(sel, with: data as NSData)
        guard let obj = unmanaged?.takeUnretainedValue() else { return nil }

        if let attr = obj as? NSAttributedString {
            let s = attr.string
            return s.isEmpty ? nil : s
        }
        if let str = obj as? String {
            return str.isEmpty ? nil : str
        }
        // Unknown object — fall through to byte scan.
        return nil
    }

    // MARK: - Byte-level fallback

    private static func extractFromTypedstream(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        let marker: [UInt8] = Array("NSString".utf8)
        guard let hit = indexOf(marker, in: bytes) else { return nil }

        // After the class marker there's a "+" (0x2B) byte or version marker,
        // then one of:
        //   - 0x01..0x7F        : 1-byte length followed by UTF-8 bytes
        //   - 0x81 LL HH        : 2-byte little-endian length followed by UTF-8
        //   - 0x82 LL ML MH HH  : 4-byte little-endian length (rare)
        var p = hit + marker.count

        // Skip a reasonable amount of framing metadata.
        let maxSkip = min(p + 24, bytes.count)
        while p < maxSkip {
            let b = bytes[p]
            // Most useful: find a non-control byte that could be a length prefix.
            if b >= 0x01 && b <= 0x7F {
                let len = Int(b)
                let start = p + 1
                let end = start + len
                if end <= bytes.count, len >= 2 {
                    if let s = decodeUTF8(bytes, start: start, end: end), isReasonableText(s) {
                        return s
                    }
                }
            } else if b == 0x81 && p + 3 <= bytes.count {
                let len = Int(bytes[p + 1]) | (Int(bytes[p + 2]) << 8)
                let start = p + 3
                let end = start + len
                if end <= bytes.count, len >= 2, len < 1_000_000 {
                    if let s = decodeUTF8(bytes, start: start, end: end), isReasonableText(s) {
                        return s
                    }
                }
            } else if b == 0x82 && p + 5 <= bytes.count {
                let len = Int(bytes[p + 1]) |
                          (Int(bytes[p + 2]) << 8) |
                          (Int(bytes[p + 3]) << 16) |
                          (Int(bytes[p + 4]) << 24)
                let start = p + 5
                let end = start + len
                if end <= bytes.count, len >= 2, len < 10_000_000 {
                    if let s = decodeUTF8(bytes, start: start, end: end), isReasonableText(s) {
                        return s
                    }
                }
            }
            p += 1
        }
        return nil
    }

    private static func decodeUTF8(_ bytes: [UInt8], start: Int, end: Int) -> String? {
        guard start < end, end <= bytes.count else { return nil }
        let slice = Array(bytes[start..<end])
        return String(bytes: slice, encoding: .utf8)
    }

    private static func isReasonableText(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        let scalars = s.unicodeScalars
        let printable = scalars.lazy.filter {
            $0.value >= 0x20 || $0 == "\n" || $0 == "\t" || $0 == "\r"
        }
        let total = scalars.count
        let good = printable.reduce(0) { acc, _ in acc + 1 }
        guard total > 0 else { return false }
        return Double(good) / Double(total) > 0.8
    }

    private static func indexOf(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        let last = haystack.count - needle.count
        var i = 0
        while i <= last {
            var match = true
            for j in 0..<needle.count {
                if haystack[i + j] != needle[j] { match = false; break }
            }
            if match { return i }
            i += 1
        }
        return nil
    }
}
