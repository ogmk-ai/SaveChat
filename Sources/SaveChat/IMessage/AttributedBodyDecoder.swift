import Foundation

/// Since macOS Ventura / iOS 16, many messages leave `message.text` empty and store
/// the text only in `message.attributedBody`, an NSAttributedString archived in
/// Apple's legacy "typedstream" format. We read the string out of the stream
/// directly rather than using NSUnarchiver, which can crash on unexpected data.
enum AttributedBodyDecoder {
    private static let markers: [[UInt8]] = [Array("NSString".utf8), Array("NSMutableString".utf8)]

    static func decode(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        for marker in markers {
            guard let markerEnd = find(marker, in: bytes) else { continue }
            if let s = readString(bytes, after: markerEnd) { return s }
        }
        return nil
    }

    private static func find(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
        guard hay.count >= needle.count else { return nil }
        outer: for i in 0...(hay.count - needle.count) {
            for j in 0..<needle.count where hay[i + j] != needle[j] { continue outer }
            return i + needle.count
        }
        return nil
    }

    /// After the class name the stream holds a few type bytes ending in '+' (0x2B),
    /// then the length, then the UTF-8 bytes.
    private static func readString(_ b: [UInt8], after start: Int) -> String? {
        var i = start
        let limit = min(b.count, start + 16)
        while i < limit && b[i] != 0x2B { i += 1 }
        guard i < limit else { return nil }
        i += 1
        guard i < b.count else { return nil }

        var length = 0
        switch b[i] {
        case 0x81:
            guard i + 2 < b.count else { return nil }
            length = Int(b[i + 1]) | (Int(b[i + 2]) << 8)
            i += 3
        case 0x82:
            guard i + 4 < b.count else { return nil }
            length = Int(b[i + 1]) | (Int(b[i + 2]) << 8) | (Int(b[i + 3]) << 16) | (Int(b[i + 4]) << 24)
            i += 5
        default:
            length = Int(b[i])
            i += 1
        }
        guard length > 0, i + length <= b.count else { return nil }
        return String(bytes: b[i..<(i + length)], encoding: .utf8)
    }
}
