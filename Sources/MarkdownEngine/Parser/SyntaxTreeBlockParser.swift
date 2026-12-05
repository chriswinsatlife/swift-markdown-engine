import Foundation

extension BlockParser {

    static func syntaxTreeBlocks(_ text: String, registry: ExtensionRegistry) -> [Block] {
        let ns = text as NSString
        let length = ns.length
        guard length > 0 else { return [] }
        let tree = MarkdownSyntaxTree.parseKeepingUnclosedFencesLiteral(text, options: InlineParser.syntaxOptions(for: registry), maximumDepth: 1)

        var lines: [NSRange] = []
        var cursor = 0
        while cursor < length {
            let line = ns.lineRange(for: NSRange(location: cursor, length: 0))
            lines.append(line)
            cursor = NSMaxRange(line)
        }
        func lineIndex(containing location: Int) -> Int {
            var low = 0
            var high = lines.count - 1
            while low < high {
                let middle = (low + high + 1) / 2
                if lines[middle].location <= location { low = middle } else { high = middle - 1 }
            }
            return low
        }
        func isBlankLine(_ index: Int) -> Bool {
            let line = lines[index]
            for position in line.location ..< NSMaxRange(line) {
                let character = ns.character(at: position)
                if character != 0x20, character != 0x09, character != 0x0A, character != 0x0D { return false }
            }
            return true
        }
        func span(_ first: Int, _ last: Int) -> NSRange {
            NSRange(location: lines[first].location, length: NSMaxRange(lines[last]) - lines[first].location)
        }

        var blocks: [Block] = []
        var nextLine = 0

        func appendGap(upTo endLine: Int) {
            var index = nextLine
            while index < endLine {
                let blank = isBlankLine(index)
                var last = index
                while last + 1 < endLine, isBlankLine(last + 1) == blank { last += 1 }
                blocks.append(Block(kind: blank ? .blank : .paragraph, range: span(index, last)))
                index = last + 1
            }
            nextLine = max(nextLine, endLine)
        }

        for child in tree.root.children {
            let node = tree.nodes[child]
            guard node.range.length > 0 else { continue }
            var first = lineIndex(containing: node.range.location)
            var last = lineIndex(containing: max(node.range.location, NSMaxRange(node.range) - 1))
            while last > first, isBlankLine(last) { last -= 1 }
            if first < nextLine { first = nextLine }
            guard first <= last else { continue }
            appendGap(upTo: first)
            let kind = blockKind(for: node, first: first, last: last, lines: lines, ns: ns)
            if kind == .list {
                var index = first
                while index <= last {
                    let blank = isBlankLine(index)
                    var end = index
                    while end + 1 <= last, isBlankLine(end + 1) == blank { end += 1 }
                    blocks.append(Block(kind: blank ? .blank : .list, range: span(index, end)))
                    index = end + 1
                }
            } else {
                blocks.append(Block(kind: kind, range: span(first, last)))
            }
            nextLine = last + 1
        }
        appendGap(upTo: lines.count)
        return blocks
    }

    private static func blockKind(for node: MarkdownSyntaxNode, first: Int, last: Int, lines: [NSRange], ns: NSString) -> BlockKind {
        func lineText(_ index: Int) -> String { ns.substring(with: lines[index]) }
        switch node.kind {
        case .paragraph:
            let trimmed = ns.substring(with: NSRange(location: lines[first].location,
                                                     length: NSMaxRange(lines[last]) - lines[first].location))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 4, trimmed.hasPrefix("$$"), trimmed.hasSuffix("$$") { return .blockLatex }
            return .paragraph
        case .heading:
            return .heading
        case .blockQuote:
            return .blockquote
        case .codeBlock(let fenced, _):
            guard fenced, last > first, lineText(first).hasPrefix("```"), lineText(last).hasPrefix("```") else {
                return .paragraph
            }
            return .fencedCode
        case .list:
            return .list
        case .table:
            for index in first ... last {
                let trimmed = lineText(index).trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.count >= 2, trimmed.hasPrefix("|"), trimmed.hasSuffix("|") else { return .paragraph }
            }
            return .table
        case .thematicBreak:
            return .thematicBreak
        default:
            return .paragraph
        }
    }
}

extension MarkdownSyntaxTree {

    static func parseKeepingUnclosedFencesLiteral(_ text: String, options: MarkdownSyntaxOptions, maximumDepth: Int = Int.max) -> MarkdownSyntaxTree {
        var source = text
        var tree = parse(source, options: options, maximumDepth: maximumDepth)
        var attempts = 0
        while attempts < 64, let opener = firstUnclosedFenceOpener(in: tree, text: source as NSString) {
            let ns = NSMutableString(string: source)
            ns.replaceCharacters(in: opener, with: String(repeating: "\u{2007}", count: opener.length))
            source = ns as String
            tree = parse(source, options: options, maximumDepth: maximumDepth)
            attempts += 1
        }
        return tree
    }

    private static func firstUnclosedFenceOpener(in tree: MarkdownSyntaxTree, text ns: NSString) -> NSRange? {
        for child in tree.root.children {
            let node = tree.nodes[child]
            guard case .codeBlock(fenced: true, _) = node.kind, node.range.length > 0 else { continue }
            let firstLine = ns.lineRange(for: NSRange(location: node.range.location, length: 0))
            let lastLine = ns.lineRange(for: NSRange(location: max(node.range.location, NSMaxRange(node.range) - 1), length: 0))
            var start = firstLine.location
            while start < NSMaxRange(firstLine), ns.character(at: start) == 0x20 { start += 1 }
            guard start < NSMaxRange(firstLine) else { continue }
            let fence = ns.character(at: start)
            guard fence == 0x60 || fence == 0x7E else { continue }
            var runEnd = start
            while runEnd < NSMaxRange(firstLine), ns.character(at: runEnd) == fence { runEnd += 1 }
            let openingLength = runEnd - start
            if lastLine.location > firstLine.location {
                let closing = ns.substring(with: lastLine).trimmingCharacters(in: .whitespacesAndNewlines)
                if closing.utf16.count >= openingLength, closing.utf16.allSatisfy({ $0 == fence }) { continue }
            }
            return NSRange(location: start, length: openingLength)
        }
        return nil
    }
}

extension MarkdownTokenizer {

    static func tokensReusingUnchangedBlocks(oldBlocks: [Block], prevTokens: [MarkdownToken], newBlocks: [Block],
                                             ns: NSString, diff: BufferDiff, registry: ExtensionRegistry) -> [MarkdownToken] {
        let delta = diff.delta
        var prefix = 0
        let shared = min(oldBlocks.count, newBlocks.count)
        while prefix < shared, oldBlocks[prefix] == newBlocks[prefix], NSMaxRange(newBlocks[prefix].range) <= diff.changeStart {
            prefix += 1
        }
        var suffix = 0
        while suffix < shared - prefix {
            let old = oldBlocks[oldBlocks.count - 1 - suffix]
            let new = newBlocks[newBlocks.count - 1 - suffix]
            guard old.range.location >= diff.changeEndOld, old.kind == new.kind,
                  old.range.location + delta == new.range.location, old.range.length == new.range.length else { break }
            suffix += 1
        }
        let oldPrefixEnd = prefix > 0 ? NSMaxRange(oldBlocks[prefix - 1].range) : 0
        let oldSuffixStart = suffix > 0 ? oldBlocks[oldBlocks.count - suffix].range.location : Int.max
        var result: [MarkdownToken] = []
        result.reserveCapacity(prevTokens.count + 8)
        for token in prevTokens where NSMaxRange(token.range) <= oldPrefixEnd && token.range.location < oldPrefixEnd {
            result.append(token)
        }
        if prefix <= newBlocks.count - 1 - suffix {
            for index in prefix ... (newBlocks.count - 1 - suffix) {
                let block = newBlocks[index]
                let relative = cachedBlockTokens(kind: block.kind, sub: ns.substring(with: block.range), registry: registry)
                result.append(contentsOf: relative.map { $0.movedForward(by: block.range.location) })
            }
        }
        if suffix > 0 {
            for token in prevTokens where token.range.location >= oldSuffixStart {
                result.append(token.movedForward(by: delta))
            }
        }
        return result
    }
}

extension MarkdownToken {
    func movedForward(by delta: Int) -> MarkdownToken {
        func move(_ range: NSRange) -> NSRange { NSRange(location: range.location + delta, length: range.length) }
        return MarkdownToken(kind: kind, range: move(range), contentRange: move(contentRange), markerRanges: markerRanges.map(move))
    }
}
