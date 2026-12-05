#if os(macOS)
import AppKit

@MainActor
enum AppleNotesPasteboardReader {
    @objc(MarkdownEngineAppleNotesPasteboardTransfer)
    private final class Transfer: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        let attributedStringData: Data

        required init?(coder: NSCoder) {
            guard let data = coder.decodeObject(of: NSData.self, forKey: "attributedStringData") as Data? else { return nil }
            attributedStringData = data
        }

        func encode(with coder: NSCoder) { coder.encode(attributedStringData, forKey: "attributedStringData") }
    }

    private enum Field {
        case integer(UInt64)
        case data(Data)
    }

    static func attributedText(from item: NSPasteboardItem) -> NSAttributedString? {
        guard let data = item.data(forType: NSPasteboard.PasteboardType("com.apple.notes.richtext")),
              let archive = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        archive.requiresSecureCoding = true
        archive.decodingFailurePolicy = .setErrorAndReturn
        archive.setClass(Transfer.self, forClassName: "ICNotePasteboardData")
        guard let transfer = archive.decodeObject(of: Transfer.self, forKey: NSKeyedArchiveRootObjectKey),
              let note = fields(transfer.attributedStringData),
              let textData = payload(note, 2), let text = String(data: textData, encoding: .utf8) else { return nil }
        archive.finishDecoding()
        let rich = item.data(forType: .rtf).flatMap {
            try? NSAttributedString(data: $0, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        }
        let attributed = NSMutableAttributedString(attributedString: rich ?? NSAttributedString(string: text))
        guard attributed.string.trimmingCharacters(in: .newlines) == text.trimmingCharacters(in: .newlines) else { return rich }
        var offset = 0
        var checklist: [(Int, Bool)] = []
        var seenParagraphs: Set<Int> = []
        for value in note[5] ?? [] {
            guard case let .data(runData) = value, let run = fields(runData), let length = integer(run, 1) else { continue }
            guard length <= attributed.length - offset else { return rich }
            defer { offset += length }
            guard offset < attributed.length, let styleData = payload(run, 2), let style = fields(styleData) else { continue }
            let range = (attributed.string as NSString).paragraphRange(for: NSRange(location: offset, length: 0))
            guard seenParagraphs.insert(range.location).inserted else { continue }
            let paragraph = ((attributed.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            switch integer(style, 1) {
            case 0: paragraph.headerLevel = 1
            case 1: paragraph.headerLevel = 2
            case 2: paragraph.headerLevel = 3
            case 103:
                let info = payload(style, 5).flatMap(fields)
                checklist.append((range.location, info.flatMap { integer($0, 2) } == 1))
                if paragraph.textLists.isEmpty { paragraph.textLists = [NSTextList(markerFormat: .disc, options: 0)] }
            default: break
            }
            attributed.addAttribute(.paragraphStyle, value: paragraph, range: range)
        }
        for (location, checked) in checklist.reversed() {
            let paragraph = attributed.attribute(.paragraphStyle, at: location, effectiveRange: nil)
            var attributes: [NSAttributedString.Key: Any] = [:]
            attributes[.paragraphStyle] = paragraph
            attributed.insert(NSAttributedString(string: checked ? "[x] " : "[ ] ", attributes: attributes), at: location)
        }
        return attributed
    }

    private static func payload(_ message: [Int: [Field]], _ number: Int) -> Data? {
        guard case let .data(data)? = message[number]?.first else { return nil }
        return data
    }

    private static func integer(_ message: [Int: [Field]], _ number: Int) -> Int? {
        guard case let .integer(value)? = message[number]?.first, value <= UInt64(Int.max) else { return nil }
        return Int(value)
    }

    private static func fields(_ data: Data) -> [Int: [Field]]? {
        let input = Array(data)
        var position = 0
        var result: [Int: [Field]] = [:]
        func varint() -> UInt64? {
            var result: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard position < input.count else { return nil }
                let value = input[position]
                position += 1
                if shift == 63, value > 1 { return nil }
                result |= UInt64(value & 0x7F) << shift
                if value & 0x80 == 0 { return result }
            }
            return nil
        }
        while position < input.count {
            guard let key = varint(), key >> 3 > 0, key >> 3 <= UInt64(Int.max) else { return nil }
            let number = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard let value = varint() else { return nil }
                result[number, default: []].append(.integer(value))
            case 1:
                guard input.count - position >= 8 else { return nil }
                position += 8
            case 2:
                guard let count = varint(), count <= UInt64(input.count - position) else { return nil }
                let end = position + Int(count)
                result[number, default: []].append(.data(Data(input[position..<end])))
                position = end
            case 5:
                guard input.count - position >= 4 else { return nil }
                position += 4
            default: return nil
            }
        }
        return result
    }
}
#endif
