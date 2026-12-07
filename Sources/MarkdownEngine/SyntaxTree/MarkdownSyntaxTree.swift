import Foundation
import MarkdownSyntaxParserFFI

public struct MarkdownSyntaxOptions: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let tables = MarkdownSyntaxOptions(rawValue: 1)
    public static let footnotes = MarkdownSyntaxOptions(rawValue: 2)
    public static let strikethrough = MarkdownSyntaxOptions(rawValue: 4)
    public static let taskLists = MarkdownSyntaxOptions(rawValue: 8)
    public static let frontMatter = MarkdownSyntaxOptions(rawValue: 16)
    public static let math = MarkdownSyntaxOptions(rawValue: 32)
    public static let blockQuoteAlerts = MarkdownSyntaxOptions(rawValue: 64)
    public static let wikiLinks = MarkdownSyntaxOptions(rawValue: 128)
    public static let autolinkLiterals = MarkdownSyntaxOptions(rawValue: 256)
    public static let singleTildeSubscript = MarkdownSyntaxOptions(rawValue: 512)

    public static let githubFlavored: MarkdownSyntaxOptions = [.tables, .footnotes, .strikethrough, .taskLists, .autolinkLiterals]
}

public enum MarkdownTableAlignment: Equatable, Sendable {
    case none, left, center, right
}

public enum MarkdownLinkKind: Equatable, Sendable {
    case inline, reference, referenceUnknown, collapsed, collapsedUnknown, shortcut, shortcutUnknown, autolink, email, wikiLink, wikiLinkWithLabel
}

public enum MarkdownSyntaxKind: Equatable, Sendable {
    case document
    case paragraph
    case heading(level: Int)
    case blockQuote(alert: Int)
    case codeBlock(fenced: Bool, info: String)
    case htmlBlock
    case list(ordered: Bool, start: Int)
    case item
    case footnoteDefinition(label: String)
    case definitionList
    case definitionListTitle
    case definitionListDefinition
    case table(alignments: [MarkdownTableAlignment])
    case tableHead
    case tableRow
    case tableCell
    case emphasis
    case strong
    case strikethrough
    case superscript
    case `subscript`
    case link(kind: MarkdownLinkKind, destination: String, title: String)
    case image(kind: MarkdownLinkKind, destination: String, title: String)
    case frontMatter(pluses: Bool)
    case text(String)
    case code(String)
    case html(String)
    case inlineHTML(String)
    case softBreak
    case hardBreak
    case thematicBreak
    case taskMarker(checked: Bool)
    case footnoteReference(label: String)
    case inlineMath(String)
    case displayMath(String)

    var isBlockQuote: Bool {
        if case .blockQuote = self { return true }
        return false
    }

    public var isContainer: Bool {
        switch self {
        case .text, .code, .html, .inlineHTML, .softBreak, .hardBreak, .thematicBreak, .taskMarker, .footnoteReference, .inlineMath, .displayMath:
            return false
        default:
            return true
        }
    }
}

struct QuoteHeadingRecord: Equatable, Sendable {
    let range: NSRange
    let level: Int
    let depth: Int
}

struct QuoteContinuationRecord: Equatable, Sendable {
    let lineStart: Int
    let depth: Int
}

struct QuoteHTMLRecord: Equatable, Sendable {
    let range: NSRange
    let depth: Int
}

public struct MarkdownSyntaxNode: Equatable, Sendable {
    public let kind: MarkdownSyntaxKind
    public internal(set) var range: NSRange
    public let parent: Int
    public internal(set) var children: [Int]
}

public struct MarkdownSyntaxTree: Sendable {
    public let nodes: [MarkdownSyntaxNode]
    public let length: Int
    var listFencedCodeRanges: [NSRange] = []
    var listItemStarts: [Int] = []
    var quoteHeadings: [QuoteHeadingRecord] = []
    var quoteContinuationLines: [QuoteContinuationRecord] = []
    var listHTMLRanges: [NSRange] = []
    var quoteHTMLBlocks: [QuoteHTMLRecord] = []

    public var root: MarkdownSyntaxNode { nodes[0] }

    public func children(of index: Int) -> [MarkdownSyntaxNode] {
        nodes[index].children.map { nodes[$0] }
    }

    public static func parse(_ text: String, options: MarkdownSyntaxOptions = .githubFlavored) -> MarkdownSyntaxTree {
        parse(text, options: options, maximumDepth: Int.max)
    }

    static func parse(_ text: String, options: MarkdownSyntaxOptions, maximumDepth: Int) -> MarkdownSyntaxTree {
        let ns = text as NSString
        let length = ns.length
        let units = UnsafeMutableBufferPointer<UInt16>.allocate(capacity: max(length, 1))
        defer { units.deallocate() }
        ns.getCharacters(units.baseAddress!, range: NSRange(location: 0, length: length))
        return parse(utf16: UnsafeBufferPointer(rebasing: units[0 ..< length]), options: options, maximumDepth: maximumDepth)
    }

    static func parse(utf16 units: UnsafeBufferPointer<UInt16>, options: MarkdownSyntaxOptions, maximumDepth: Int) -> MarkdownSyntaxTree {
        let length = units.count
        let capacity = length * 3 + 1
        let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        let utf16OffsetByUTF8Offset = UnsafeMutablePointer<Int32>.allocate(capacity: capacity)
        defer {
            bytes.deallocate()
            utf16OffsetByUTF8Offset.deallocate()
        }
        let utf8Count = transcodeToUTF8(units, bytes: bytes, utf16OffsetByUTF8Offset: utf16OffsetByUTF8Offset)
        let result = markdown_syntax_parse(bytes, utf8Count, options.rawValue)
        defer { markdown_syntax_parse_result_free(result) }
        let records = UnsafeBufferPointer(start: result.records, count: result.record_count)
        let strings = UnsafeBufferPointer(start: result.strings, count: result.strings_length)
        func string(_ record: MarkdownSyntaxRecord) -> String {
            guard record.string_length > 0 else { return "" }
            let slice = UnsafeBufferPointer(rebasing: strings[Int(record.string_start) ..< Int(record.string_start + record.string_length)])
            return String(decoding: slice, as: UTF8.self)
        }
        func utf16Range(_ record: MarkdownSyntaxRecord) -> NSRange {
            let start = Int(utf16OffsetByUTF8Offset[min(Int(record.start), utf8Count)])
            let end = Int(utf16OffsetByUTF8Offset[min(Int(record.end), utf8Count)])
            return NSRange(location: start, length: max(0, end - start))
        }

        var nodes = [MarkdownSyntaxNode(kind: .document, range: NSRange(location: 0, length: length), parent: -1, children: [])]
        var stack = [0]
        var skippedDepth = 0
        var skippedBlockQuoteDepth = 0
        var skippedTags: [UInt32] = []
        var listFencedCodeRanges: [NSRange] = []
        var listItemStarts: [Int] = []
        var quoteHeadings: [QuoteHeadingRecord] = []
        var quoteContinuationLines: [QuoteContinuationRecord] = []
        var listHTMLRanges: [NSRange] = []
        var quoteHTMLBlocks: [QuoteHTMLRecord] = []
        var topLevelIsBlockQuote = false
        var index = 0
        while index < records.count {
            let record = records[index]
            index += 1
            if skippedDepth > 0 || (stack.count > maximumDepth && record.record_type != 2) {
                var quoteDepth = skippedBlockQuoteDepth + (topLevelIsBlockQuote ? 1 : 0)
                if quoteDepth > 0, skippedBlockQuoteDepth > 0, record.record_type == 1 || record.record_type == 7 || record.record_type == 8 {
                    quoteDepth = (topLevelIsBlockQuote ? 1 : 0) + (skippedTags.firstIndex { $0 != 3 } ?? skippedTags.count)
                }
                if quoteDepth > 0, record.record_type == 1, record.tag == 2 {
                    quoteHeadings.append(QuoteHeadingRecord(range: utf16Range(record), level: Int(record.first_value), depth: quoteDepth))
                } else if quoteDepth > 0, record.record_type == 1, record.tag == 5,
                          !skippedTags[(skippedTags.firstIndex { $0 != 3 } ?? skippedTags.count)...].contains(3) {
                    quoteHTMLBlocks.append(QuoteHTMLRecord(range: utf16Range(record), depth: quoteDepth))
                } else if quoteDepth > 0, record.record_type == 7 || record.record_type == 8,
                          let lineStart = lineStartAfterBreak(at: utf16Range(record).location, units: units),
                          quoteMarkerCount(lineAt: lineStart, units: units) < quoteDepth {
                    quoteContinuationLines.append(QuoteContinuationRecord(lineStart: lineStart, depth: quoteDepth))
                }
                if record.record_type == 1 {
                    if skippedBlockQuoteDepth == 0, case .list = nodes[stack[stack.count - 1]].kind {
                        if record.tag == 4, record.first_value != 0 {
                            listFencedCodeRanges.append(utf16Range(record))
                        } else if record.tag == 5 {
                            listHTMLRanges.append(utf16Range(record))
                        } else if record.tag == 7 {
                            listItemStarts.append(itemRangeStartingAtMarker(utf16Range(record), units: units).location)
                        }
                    }
                    if record.tag == 3 { skippedBlockQuoteDepth += 1 }
                    skippedTags.append(record.tag)
                    skippedDepth += 1
                    while index < records.count, records[index].record_type == 14 || records[index].record_type == 15 { index += 1 }
                } else if record.record_type == 2 {
                    if skippedTags.popLast() == 3 { skippedBlockQuoteDepth -= 1 }
                    skippedDepth -= 1
                }
                continue
            }
            let range = utf16Range(record)
            func append(_ kind: MarkdownSyntaxKind) -> Int {
                let parent = stack.last ?? 0
                nodes.append(MarkdownSyntaxNode(kind: kind, range: range, parent: parent, children: []))
                let created = nodes.count - 1
                nodes[parent].children.append(created)
                return created
            }
            switch record.record_type {
            case 1:
                var kind = startKind(record, string: string(record))
                if case .table = kind {
                    var alignments: [MarkdownTableAlignment] = []
                    while index < records.count, records[index].record_type == 14 {
                        alignments.append(tableAlignment(records[index].first_value))
                        index += 1
                    }
                    kind = .table(alignments: alignments)
                }
                if index < records.count, records[index].record_type == 15 {
                    let title = string(records[index])
                    index += 1
                    switch kind {
                    case .link(let linkKind, let destination, _): kind = .link(kind: linkKind, destination: destination, title: title)
                    case .image(let linkKind, let destination, _): kind = .image(kind: linkKind, destination: destination, title: title)
                    default: break
                    }
                }
                let created = append(kind)
                if stack.count == 1 { topLevelIsBlockQuote = kind.isBlockQuote }
                if case .item = kind { nodes[created].range = itemRangeStartingAtMarker(range, units: units) }
                stack.append(created)
            case 2:
                if stack.count > 1 { stack.removeLast() }
            case 3: _ = append(.text(string(record)))
            case 4: _ = append(.code(string(record)))
            case 5: _ = append(.html(string(record)))
            case 6: _ = append(.inlineHTML(string(record)))
            case 7: _ = append(.softBreak)
            case 8: _ = append(.hardBreak)
            case 9: _ = append(.thematicBreak)
            case 10: _ = append(.taskMarker(checked: record.first_value != 0))
            case 11: _ = append(.footnoteReference(label: string(record)))
            case 12: _ = append(.inlineMath(string(record)))
            case 13: _ = append(.displayMath(string(record)))
            default: break
            }
        }
        var tree = MarkdownSyntaxTree(nodes: nodes, length: length)
        tree.listFencedCodeRanges = listFencedCodeRanges
        tree.listItemStarts = listItemStarts
        tree.quoteHeadings = quoteHeadings
        tree.quoteContinuationLines = quoteContinuationLines
        tree.listHTMLRanges = listHTMLRanges
        tree.quoteHTMLBlocks = quoteHTMLBlocks
        return tree
    }

    private static func lineStartAfterBreak(at location: Int, units: UnsafeBufferPointer<UInt16>) -> Int? {
        var index = location
        while index < units.count, !UTF16Lines.isLineTerminator(units[index]) { index += 1 }
        guard index < units.count else { return nil }
        index += units[index] == 0x0D && index + 1 < units.count && units[index + 1] == 0x0A ? 2 : 1
        return index < units.count ? index : nil
    }

    static func quoteMarkerCount(lineAt start: Int, units: UnsafeBufferPointer<UInt16>) -> Int {
        var index = start
        var indent = 0
        while index < units.count, indent < 3, units[index] == 0x20 || units[index] == 0x09 {
            index += 1
            indent += 1
        }
        var level = 0
        while index < units.count, units[index] == 0x3E {
            level += 1
            index += 1
            var next = index
            while next < units.count, units[next] == 0x20 || units[next] == 0x09 { next += 1 }
            guard next < units.count, units[next] == 0x3E else { break }
            index = next
        }
        return level
    }

    private static func itemRangeStartingAtMarker(_ range: NSRange, units: UnsafeBufferPointer<UInt16>) -> NSRange {
        var start = range.location
        let end = min(NSMaxRange(range), units.count)
        while start < end {
            let character = units[start]
            guard character == 0x0A || character == 0x0D else { break }
            start += 1
        }
        return NSRange(location: start, length: end - start)
    }

    private static func transcodeToUTF8(_ units: UnsafeBufferPointer<UInt16>, bytes: UnsafeMutablePointer<UInt8>,
                                        utf16OffsetByUTF8Offset offsets: UnsafeMutablePointer<Int32>) -> Int {
        let length = units.count
        var input = 0
        var output = 0
        while input < length {
            let unit = units[input]
            let start = Int32(input)
            if unit < 0x80 {
                bytes[output] = UInt8(unit)
                offsets[output] = start
                output += 1
                input += 1
            } else if unit < 0x800 {
                bytes[output] = UInt8(0xC0 | (unit >> 6))
                bytes[output + 1] = UInt8(0x80 | (unit & 0x3F))
                offsets[output] = start
                offsets[output + 1] = start
                output += 2
                input += 1
            } else if unit >= 0xD800, unit < 0xDC00, input + 1 < length, units[input + 1] >= 0xDC00, units[input + 1] < 0xE000 {
                let scalar = 0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(units[input + 1]) - 0xDC00)
                bytes[output] = UInt8(0xF0 | (scalar >> 18))
                bytes[output + 1] = UInt8(0x80 | ((scalar >> 12) & 0x3F))
                bytes[output + 2] = UInt8(0x80 | ((scalar >> 6) & 0x3F))
                bytes[output + 3] = UInt8(0x80 | (scalar & 0x3F))
                for index in 0 ..< 4 { offsets[output + index] = start }
                output += 4
                input += 2
            } else {
                let scalar: UInt16 = unit >= 0xD800 && unit < 0xE000 ? 0xFFFD : unit
                bytes[output] = UInt8(0xE0 | (scalar >> 12))
                bytes[output + 1] = UInt8(0x80 | ((scalar >> 6) & 0x3F))
                bytes[output + 2] = UInt8(0x80 | (scalar & 0x3F))
                for index in 0 ..< 3 { offsets[output + index] = start }
                output += 3
                input += 1
            }
        }
        offsets[output] = Int32(length)
        return output
    }

    private static func tableAlignment(_ value: UInt32) -> MarkdownTableAlignment {
        switch value {
        case 1: return .left
        case 2: return .center
        case 3: return .right
        default: return .none
        }
    }

    private static func linkKind(_ value: UInt32) -> MarkdownLinkKind {
        switch value {
        case 2: return .reference
        case 3: return .referenceUnknown
        case 4: return .collapsed
        case 5: return .collapsedUnknown
        case 6: return .shortcut
        case 7: return .shortcutUnknown
        case 8: return .autolink
        case 9: return .email
        case 10: return .wikiLink
        case 11: return .wikiLinkWithLabel
        default: return .inline
        }
    }

    private static func startKind(_ record: MarkdownSyntaxRecord, string: String) -> MarkdownSyntaxKind {
        switch record.tag {
        case 1: return .paragraph
        case 2: return .heading(level: Int(record.first_value))
        case 3: return .blockQuote(alert: Int(record.first_value))
        case 4: return .codeBlock(fenced: record.first_value != 0, info: string)
        case 5: return .htmlBlock
        case 6: return .list(ordered: record.first_value != 0, start: Int(record.second_value))
        case 7: return .item
        case 8: return .footnoteDefinition(label: string)
        case 9: return .table(alignments: [])
        case 10: return .tableHead
        case 11: return .tableRow
        case 12: return .tableCell
        case 13: return .emphasis
        case 14: return .strong
        case 15: return .strikethrough
        case 16: return .link(kind: linkKind(record.first_value), destination: string, title: "")
        case 17: return .image(kind: linkKind(record.first_value), destination: string, title: "")
        case 18: return .frontMatter(pluses: record.first_value != 0)
        case 19: return .definitionList
        case 20: return .definitionListTitle
        case 21: return .definitionListDefinition
        case 22: return .superscript
        case 23: return .subscript
        default: return .paragraph
        }
    }
}
