import Foundation

extension BlockParser {

    static func syntaxTreeBlocks(_ text: String, registry: ExtensionRegistry, documentStart: Bool = true) -> [Block] {
        let ns = text as NSString
        let length = ns.length
        guard length > 0 else { return [] }
        let storage = UnsafeMutableBufferPointer<UInt16>.allocate(capacity: length)
        defer { storage.deallocate() }
        ns.getCharacters(storage.baseAddress!, range: NSRange(location: 0, length: length))
        let units = UnsafeBufferPointer(storage)
        let frontMatter = documentStart ? FrontMatter.block(in: units) : nil
        let bodyStart = frontMatter.map { NSMaxRange($0.range) } ?? 0
        let tree = MarkdownSyntaxTree.parseKeepingUnclosedFencesLiteral(
            utf16: UnsafeBufferPointer(rebasing: storage[bodyStart ..< length]),
            options: InlineParser.syntaxOptions(for: registry),
            maximumDepth: 1
        )

        let lines = UTF16Lines.ranges(in: units)
        let blankLines = lines.map { UTF16Lines.isBlank($0, in: units) }
        func lineIndex(containing location: Int) -> Int {
            var low = 0
            var high = lines.count - 1
            while low < high {
                let middle = (low + high + 1) / 2
                if lines[middle].location <= location { low = middle } else { high = middle - 1 }
            }
            return low
        }
        func span(_ first: Int, _ last: Int) -> NSRange {
            NSRange(location: lines[first].location, length: NSMaxRange(lines[last]) - lines[first].location)
        }

        var blocks: [Block] = []
        var nextLine = 0
        if let frontMatter {
            blocks.append(Block(kind: .frontMatter, range: frontMatter.range))
            nextLine = bodyStart < length ? lineIndex(containing: bodyStart) : lines.count
        }

        func appendGap(upTo endLine: Int) {
            var index = nextLine
            while index < endLine {
                let blank = blankLines[index]
                var last = index
                while last + 1 < endLine, blankLines[last + 1] == blank { last += 1 }
                blocks.append(Block(kind: blank ? .blank : .paragraph, range: span(index, last)))
                index = last + 1
            }
            nextLine = max(nextLine, endLine)
        }

        var listCodeRanges = tree.listFencedCodeRanges[...]
        var itemStarts = tree.listItemStarts[...]
        var quoteHeadings = tree.quoteHeadings[...]
        var quoteContinuations = tree.quoteContinuationLines[...]
        var listHTML = tree.listHTMLRanges.map { NSRange(location: $0.location + bodyStart, length: $0.length) }[...]
        var quoteHTML = tree.quoteHTMLBlocks[...]
        for child in tree.root.children {
            var node = tree.nodes[child]
            guard node.range.length > 0 else { continue }
            node.range.location += bodyStart
            var first = lineIndex(containing: node.range.location)
            var last = lineIndex(containing: max(node.range.location, NSMaxRange(node.range) - 1))
            while last > first, blankLines[last] || endsInIndentation(of: lines[last], at: NSMaxRange(node.range), units: units) { last -= 1 }
            if first < nextLine { first = nextLine }
            guard first <= last else { continue }
            appendGap(upTo: first)
            let kind = blockKind(for: node, first: first, last: last, lines: lines, units: units)
            if kind == .list {
                var codeSpans: [ClosedRange<Int>] = []
                while let range = listCodeRanges.first, range.location + bodyStart < NSMaxRange(node.range) {
                    listCodeRanges = listCodeRanges.dropFirst()
                    guard range.location + bodyStart >= node.range.location,
                          let codeSpan = listFencedCodeSpan(NSRange(location: range.location + bodyStart, length: range.length),
                                                            within: first ... last, lines: lines, blankLines: blankLines, units: units),
                          codeSpan.lowerBound > (codeSpans.last?.upperBound ?? first)
                    else { continue }
                    codeSpans.append(codeSpan)
                }
                var index = first
                var nextCode = 0
                while index <= last {
                    if nextCode < codeSpans.count, codeSpans[nextCode].lowerBound == index {
                        blocks.append(Block(kind: .listFencedCode, range: span(index, codeSpans[nextCode].upperBound)))
                        index = codeSpans[nextCode].upperBound + 1
                        nextCode += 1
                        continue
                    }
                    let stop = nextCode < codeSpans.count ? codeSpans[nextCode].lowerBound - 1 : last
                    let blank = blankLines[index]
                    var end = index
                    while end + 1 <= stop, blankLines[end + 1] == blank { end += 1 }
                    let chunk = span(index, end)
                    if blank {
                        blocks.append(Block(kind: .blank, range: chunk))
                    } else {
                        while let start = itemStarts.first, start + bodyStart < chunk.location { itemStarts = itemStarts.dropFirst() }
                        var chunkStarts: [Int] = []
                        while let start = itemStarts.first, start + bodyStart < NSMaxRange(chunk) {
                            chunkStarts.append(start + bodyStart)
                            itemStarts = itemStarts.dropFirst()
                        }
                        while let html = listHTML.first, NSMaxRange(html) <= chunk.location { listHTML = listHTML.dropFirst() }
                        var chunkHTML: [NSRange] = []
                        for html in listHTML {
                            guard html.location < NSMaxRange(chunk) else { break }
                            let clipped = NSIntersectionRange(html, chunk)
                            if clipped.length > 0 { chunkHTML.append(clipped) }
                        }
                        blocks.append(Block(kind: .list, range: chunk, itemStarts: chunkStarts,
                                            htmlRanges: chunkHTML.isEmpty ? nil : chunkHTML))
                    }
                    index = end + 1
                }
            } else if kind == .blockquote {
                let range = span(first, last)
                blocks.append(Block(kind: kind, range: range,
                                    quoteLines: QuoteLineRoles.roles(in: range, headings: &quoteHeadings, continuations: &quoteContinuations, html: &quoteHTML,
                                                                     offset: bodyStart, lines: lines, lineIndex: lineIndex(containing:), units: units)))
            } else {
                blocks.append(Block(kind: kind, range: span(first, last)))
            }
            nextLine = last + 1
        }
        appendGap(upTo: lines.count)
        return blocks
    }

    private static func endsInIndentation(of line: NSRange, at end: Int, units: UnsafeBufferPointer<UInt16>) -> Bool {
        var index = line.location
        let stop = min(end, NSMaxRange(line))
        while index < stop {
            guard units[index] == 0x20 || units[index] == 0x09 else { return false }
            index += 1
        }
        return true
    }

    private static func listFencedCodeSpan(_ range: NSRange, within listLines: ClosedRange<Int>, lines: [NSRange],
                                           blankLines: [Bool], units: UnsafeBufferPointer<UInt16>) -> ClosedRange<Int>? {
        func lineIndex(containing location: Int) -> Int {
            var low = listLines.lowerBound
            var high = listLines.upperBound
            while low < high {
                let middle = (low + high + 1) / 2
                if lines[middle].location <= location { low = middle } else { high = middle - 1 }
            }
            return low
        }
        var first = lineIndex(containing: range.location)
        var last = lineIndex(containing: max(range.location, NSMaxRange(range) - 1))
        while last > first, blankLines[last] { last -= 1 }
        if FencedCodeLines.fenceRun(in: lines[first], units: units) == nil, first > listLines.lowerBound,
           FencedCodeLines.fenceRun(in: lines[first - 1], units: units) != nil {
            first -= 1
        }
        guard let opening = FencedCodeLines.fenceRun(in: lines[first], units: units) else { return nil }
        if last == first || !FencedCodeLines.closes(opening, line: lines[last], units: units) {
            var probe = last + 1
            while probe <= listLines.upperBound, blankLines[probe] { probe += 1 }
            if probe <= listLines.upperBound, probe == last + 1, FencedCodeLines.closes(opening, line: lines[probe], units: units) {
                last = probe
            }
        }
        return first ... last
    }

    private static func blockKind(for node: MarkdownSyntaxNode, first: Int, last: Int, lines: [NSRange], units: UnsafeBufferPointer<UInt16>) -> BlockKind {
        func trimmed(_ range: NSRange) -> NSRange { UTF16Lines.trimmingWhitespace(range, in: units) }
        func starts(_ range: NSRange, with prefix: [UInt16]) -> Bool {
            guard range.length >= prefix.count else { return false }
            for (offset, unit) in prefix.enumerated() where units[range.location + offset] != unit { return false }
            return true
        }
        func ends(_ range: NSRange, with suffix: [UInt16]) -> Bool {
            guard range.length >= suffix.count else { return false }
            let start = NSMaxRange(range) - suffix.count
            for (offset, unit) in suffix.enumerated() where units[start + offset] != unit { return false }
            return true
        }
        switch node.kind {
        case .paragraph:
            let content = trimmed(NSRange(location: lines[first].location, length: NSMaxRange(lines[last]) - lines[first].location))
            if content.length >= 4, starts(content, with: [0x24, 0x24]), ends(content, with: [0x24, 0x24]) { return .blockLatex }
            return .paragraph
        case .heading:
            return .heading
        case .blockQuote:
            return .blockquote
        case .codeBlock(let fenced, _):
            guard fenced, last > first, let opening = FencedCodeLines.fenceRun(in: lines[first], units: units), opening.column < 4,
                  FencedCodeLines.closes(opening, line: lines[last], units: units) else {
                return .paragraph
            }
            return .fencedCode
        case .list:
            return .list
        case .table:
            for index in first ... last {
                let content = trimmed(lines[index])
                guard content.length >= 2, starts(content, with: [0x7C]), ends(content, with: [0x7C]) else { return .paragraph }
            }
            return .table
        case .thematicBreak:
            return .thematicBreak
        case .htmlBlock:
            return .htmlBlock
        default:
            return .paragraph
        }
    }
}

enum FencedCodeLines {
    struct FenceRun: Equatable {
        let unit: UInt16
        let start: Int
        let length: Int
        let column: Int
        let bare: Bool
    }

    static func fenceRun(in line: NSRange, units: UnsafeBufferPointer<UInt16>) -> FenceRun? {
        let end = NSMaxRange(line)
        var index = line.location
        var column = 0
        while index < end, units[index] == 0x20 || units[index] == 0x09 {
            column += units[index] == 0x09 ? 4 - column % 4 : 1
            index += 1
        }
        guard index < end else { return nil }
        let unit = units[index]
        guard unit == 0x60 || unit == 0x7E else { return nil }
        let start = index
        while index < end, units[index] == unit { index += 1 }
        guard index - start >= 3 else { return nil }
        var bare = true
        for position in index ..< end {
            let character = units[position]
            if UTF16Lines.isLineTerminator(character) { break }
            if character == 0x60, unit == 0x60 { return nil }
            if character != 0x20, character != 0x09 { bare = false }
        }
        return FenceRun(unit: unit, start: start, length: index - start, column: column, bare: bare)
    }

    static func closes(_ opening: FenceRun, line: NSRange, units: UnsafeBufferPointer<UInt16>) -> Bool {
        guard let closing = fenceRun(in: line, units: units) else { return false }
        return closing.bare && closing.unit == opening.unit && closing.length >= opening.length
    }

    static func fenceRun(in line: NSRange, ns: NSString) -> FenceRun? {
        let length = min(line.length, 4096)
        guard length > 0 else { return nil }
        let storage = UnsafeMutableBufferPointer<UInt16>.allocate(capacity: length)
        defer { storage.deallocate() }
        ns.getCharacters(storage.baseAddress!, range: NSRange(location: line.location, length: length))
        guard let run = fenceRun(in: NSRange(location: 0, length: length), units: UnsafeBufferPointer(storage)) else { return nil }
        return FenceRun(unit: run.unit, start: run.start + line.location, length: run.length, column: run.column, bare: run.bare)
    }

    static func closes(_ opening: FenceRun, line: NSRange, ns: NSString) -> Bool {
        guard let closing = fenceRun(in: line, ns: ns) else { return false }
        return closing.bare && closing.unit == opening.unit && closing.length >= opening.length
    }
}

enum UTF16Lines {

    static func isLineTerminator(_ unit: UInt16) -> Bool {
        unit == 0x0A || unit == 0x0D || unit == 0x85 || unit == 0x2028 || unit == 0x2029
    }

    static func isWhitespaceOrNewline(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x09 ... 0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000 ... 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000: return true
        default: return false
        }
    }

    static func ranges(in units: UnsafeBufferPointer<UInt16>) -> [NSRange] {
        var lines: [NSRange] = []
        let length = units.count
        var start = 0
        var index = 0
        while index < length {
            let unit = units[index]
            guard isLineTerminator(unit) else {
                index += 1
                continue
            }
            var end = index + 1
            if unit == 0x0D, end < length, units[end] == 0x0A { end += 1 }
            lines.append(NSRange(location: start, length: end - start))
            start = end
            index = end
        }
        if start < length { lines.append(NSRange(location: start, length: length - start)) }
        return lines
    }

    static func lineRange(containing location: Int, in units: UnsafeBufferPointer<UInt16>) -> NSRange {
        let length = units.count
        var start = min(location, length)
        if start > 0, start < length, units[start] == 0x0A, units[start - 1] == 0x0D { start -= 1 }
        while start > 0, !isLineTerminator(units[start - 1]) { start -= 1 }
        var end = start
        while end < length, !isLineTerminator(units[end]) { end += 1 }
        if end < length {
            end += units[end] == 0x0D && end + 1 < length && units[end + 1] == 0x0A ? 2 : 1
        }
        return NSRange(location: start, length: end - start)
    }

    static func isBlank(_ line: NSRange, in units: UnsafeBufferPointer<UInt16>) -> Bool {
        for position in line.location ..< NSMaxRange(line) {
            let unit = units[position]
            if unit != 0x20, unit != 0x09, unit != 0x0A, unit != 0x0D { return false }
        }
        return true
    }

    static func trimmingWhitespace(_ range: NSRange, in units: UnsafeBufferPointer<UInt16>) -> NSRange {
        var start = range.location
        var end = NSMaxRange(range)
        while start < end, isWhitespaceOrNewline(units[start]) { start += 1 }
        while end > start, isWhitespaceOrNewline(units[end - 1]) { end -= 1 }
        return NSRange(location: start, length: end - start)
    }
}

extension MarkdownSyntaxTree {

    static func parseKeepingUnclosedFencesLiteral(_ text: String, options: MarkdownSyntaxOptions, maximumDepth: Int = Int.max) -> MarkdownSyntaxTree {
        let ns = text as NSString
        let length = ns.length
        let storage = UnsafeMutableBufferPointer<UInt16>.allocate(capacity: max(length, 1))
        defer { storage.deallocate() }
        ns.getCharacters(storage.baseAddress!, range: NSRange(location: 0, length: length))
        return parseKeepingUnclosedFencesLiteral(utf16: UnsafeBufferPointer(rebasing: storage[0 ..< length]), options: options, maximumDepth: maximumDepth)
    }

    static func parseKeepingUnclosedFencesLiteral(utf16 units: UnsafeBufferPointer<UInt16>, options: MarkdownSyntaxOptions,
                                                  maximumDepth: Int = Int.max) -> MarkdownSyntaxTree {
        var tree = parse(utf16: units, options: options, maximumDepth: maximumDepth)
        guard var opener = firstUnclosedFenceOpener(in: tree, units: units) else { return tree }
        let edited = UnsafeMutableBufferPointer<UInt16>.allocate(capacity: units.count)
        defer { edited.deallocate() }
        _ = edited.initialize(from: units)
        let editedUnits = UnsafeBufferPointer(edited)
        var attempts = 0
        while true {
            for position in opener.location ..< NSMaxRange(opener) { edited[position] = 0x2007 }
            tree = parse(utf16: editedUnits, options: options, maximumDepth: maximumDepth)
            attempts += 1
            guard attempts < 64, let next = firstUnclosedFenceOpener(in: tree, units: editedUnits) else { return tree }
            opener = next
        }
    }

    private static func firstUnclosedFenceOpener(in tree: MarkdownSyntaxTree, units: UnsafeBufferPointer<UInt16>) -> NSRange? {
        for child in tree.root.children {
            let node = tree.nodes[child]
            guard case .codeBlock(fenced: true, _) = node.kind, node.range.length > 0 else { continue }
            let firstLine = UTF16Lines.lineRange(containing: node.range.location, in: units)
            let lastLine = UTF16Lines.lineRange(containing: max(node.range.location, NSMaxRange(node.range) - 1), in: units)
            var start = firstLine.location
            while start < NSMaxRange(firstLine), units[start] == 0x20 { start += 1 }
            guard start < NSMaxRange(firstLine) else { continue }
            let fence = units[start]
            guard fence == 0x60 || fence == 0x7E else { continue }
            var runEnd = start
            while runEnd < NSMaxRange(firstLine), units[runEnd] == fence { runEnd += 1 }
            let openingLength = runEnd - start
            if lastLine.location > firstLine.location {
                let closing = UTF16Lines.trimmingWhitespace(lastLine, in: units)
                if closing.length >= openingLength,
                   (closing.location ..< NSMaxRange(closing)).allSatisfy({ units[$0] == fence }) { continue }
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
