import Foundation

extension NSAttributedString.Key {
    static let quoteListState = NSAttributedString.Key("MarkdownQuoteListState")
}

enum QuoteListGeometry {
    struct Line {
        let line: NSRange
        let level: Int
        let markerRange: NSRange
        let contentRange: NSRange
        let tokenRange: NSRange
    }

    enum Step {
        case blank
        case plain
        case item(depth: Int, whitespace: NSRange, marker: NSRange, markerGroup: NSRange, ordered: Bool, followsListLine: Bool)
        case continuation(ownerDepth: Int, whitespace: NSRange)
    }

    struct Tracker {
        private struct Fence: Equatable {
            let level: Int
            let marker: unichar
            let length: Int
            let containerColumn: Int
            let owners: Int
        }

        private struct HTMLBlockState: Equatable {
            let containerColumn: Int
            let owners: Int
        }

        private(set) var level = 0
        private(set) var contentColumns: [Int] = []
        private(set) var previousBlank = true
        private var paragraphOpen = false
        private var emptyItemOpen = false
        private var fence: Fence?
        private(set) var lineIsCode = false
        private(set) var lineIsFence = false
        private(set) var codeContainerColumn = 0
        private(set) var lineCodeStart: Int?
        private var htmlBlock: HTMLBlockState?

        var isInsideFence: Bool { fence != nil }

        private mutating func markCode(containerColumn: Int, fence isFence: Bool) {
            lineIsCode = true
            lineIsFence = isFence
            codeContainerColumn = containerColumn
        }

        var signature: String {
            var value = "\(level)|\(previousBlank ? 1 : 0)\(paragraphOpen ? 1 : 0)\(emptyItemOpen ? 1 : 0)|" + contentColumns.map(String.init).joined(separator: ",")
            if let fence { value += "|\(fence.level)\(fence.marker)\(fence.length)@\(fence.containerColumn)/\(fence.owners)" }
            if let htmlBlock { value += "|html\(htmlBlock.containerColumn)/\(htmlBlock.owners)" }
            return value
        }

        private mutating func closeLine(blank: Bool, paragraph: Bool) {
            if blank, emptyItemOpen, !contentColumns.isEmpty { contentColumns.removeLast() }
            previousBlank = blank
            paragraphOpen = paragraph
            emptyItemOpen = false
        }

        private func ownedStep(_ owners: Int, whitespace: NSRange) -> Step {
            owners > 0 ? .continuation(ownerDepth: owners - 1, whitespace: whitespace) : .plain
        }

        mutating func advance(_ quote: Line, in ns: NSString, paragraphContinuation: Bool = false, html role: QuoteLineRole? = nil) -> Step {
            guard let role, role.isHTML else {
                htmlBlock = nil
                return advanceLine(quote, in: ns, paragraphContinuation: paragraphContinuation)
            }
            let content = quote.contentRange
            let end = NSMaxRange(content)
            var index = content.location
            var column = 0
            while index < end {
                let unit = ns.character(at: index)
                if unit == 0x20 { column += 1 } else if unit == 0x09 { column += 4 - column % 4 } else { break }
                index += 1
            }
            let whitespace = NSRange(location: content.location, length: index - content.location)
            if role.kind == .html, let open = htmlBlock, quote.level == level {
                resetLineFlags()
                fence = nil
                if index == end {
                    closeLine(blank: true, paragraph: false)
                    markCode(containerColumn: open.containerColumn, fence: false)
                    return .blank
                }
                closeLine(blank: false, paragraph: false)
                markCode(containerColumn: open.containerColumn, fence: false)
                return ownedStep(open.owners, whitespace: whitespace)
            }
            let htmlStart = quote.line.location + role.htmlOffset
            if htmlStart <= index {
                resetLineFlags()
                if quote.level != level {
                    level = quote.level
                    contentColumns = []
                    closeLine(blank: true, paragraph: false)
                }
                fence = nil
                while let last = contentColumns.last, last > column { contentColumns.removeLast() }
                let containerColumn = contentColumns.last ?? 0
                htmlBlock = HTMLBlockState(containerColumn: containerColumn, owners: contentColumns.count)
                closeLine(blank: false, paragraph: false)
                markCode(containerColumn: containerColumn, fence: false)
                return ownedStep(contentColumns.count, whitespace: whitespace)
            }
            let step = advanceLine(quote, in: ns, paragraphContinuation: false)
            fence = nil
            htmlBlock = HTMLBlockState(containerColumn: contentColumns.last ?? 0, owners: contentColumns.count)
            paragraphOpen = false
            emptyItemOpen = false
            lineIsCode = true
            lineIsFence = false
            codeContainerColumn = 0
            lineCodeStart = htmlStart
            return step
        }

        private mutating func resetLineFlags() {
            lineIsCode = false
            lineIsFence = false
            codeContainerColumn = 0
            lineCodeStart = nil
        }

        private mutating func advanceLine(_ quote: Line, in ns: NSString, paragraphContinuation: Bool) -> Step {
            resetLineFlags()
            if let open = fence, quote.level > open.level {
                closeLine(blank: false, paragraph: false)
                markCode(containerColumn: 0, fence: false)
                return ownedStep(open.owners, whitespace: NSRange(location: quote.contentRange.location, length: 0))
            }
            if quote.level != level {
                level = quote.level
                contentColumns = []
                closeLine(blank: true, paragraph: false)
                fence = nil
            }
            let content = quote.contentRange
            let end = NSMaxRange(content)
            var index = content.location
            var column = 0
            while index < end {
                let unit = ns.character(at: index)
                if unit == 0x20 { column += 1 } else if unit == 0x09 { column += 4 - column % 4 } else { break }
                index += 1
            }
            let whitespace = NSRange(location: content.location, length: index - content.location)
            if paragraphContinuation, index < end { fence = nil }
            if let open = fence {
                if index == end {
                    closeLine(blank: true, paragraph: false)
                    markCode(containerColumn: open.containerColumn, fence: false)
                    return .blank
                }
                if open.owners == 0 || column >= open.containerColumn {
                    closeLine(blank: false, paragraph: false)
                    var closes = false
                    if column - open.containerColumn < 4,
                       let closing = Self.fenceRun(at: index, end: end, in: ns),
                       closing.bare, closing.marker == open.marker, closing.length >= open.length {
                        fence = nil
                        closes = true
                    }
                    markCode(containerColumn: open.containerColumn, fence: closes)
                    return ownedStep(open.owners, whitespace: whitespace)
                }
                fence = nil
                while let last = contentColumns.last, last > column { contentColumns.removeLast() }
            }
            guard index < end else {
                closeLine(blank: true, paragraph: false)
                return .blank
            }
            let followsListLine = !previousBlank && !contentColumns.isEmpty
            if previousBlank || !paragraphOpen {
                while let last = contentColumns.last, last > column { contentColumns.removeLast() }
            }
            let containerColumn = contentColumns.last(where: { $0 <= column }) ?? 0
            let blockStart = !paragraphContinuation && column - containerColumn < 4
            if blockStart, let opening = Self.fenceRun(at: index, end: end, in: ns),
               opening.marker == 0x7E || opening.infoHasNoBacktick {
                while let last = contentColumns.last, last > column { contentColumns.removeLast() }
                fence = Fence(level: level, marker: opening.marker, length: opening.length,
                              containerColumn: containerColumn, owners: contentColumns.count)
                closeLine(blank: false, paragraph: false)
                markCode(containerColumn: containerColumn, fence: true)
                return ownedStep(contentColumns.count, whitespace: whitespace)
            }
            if blockStart, isThematicBreak(from: index, to: end, in: ns) {
                contentColumns = []
                closeLine(blank: false, paragraph: false)
                return .plain
            }
            if blockStart, Self.isATXHeading(at: index, end: end, in: ns) {
                while let last = contentColumns.last, last > column { contentColumns.removeLast() }
                closeLine(blank: false, paragraph: false)
                return ownedStep(contentColumns.count, whitespace: whitespace)
            }
            if blockStart, let columns = ListGeometry.columns(ofLineAt: content.location, in: ns),
               let item = Self.itemMarker(at: index, end: end, in: ns),
               !(paragraphOpen && column >= (contentColumns.last ?? 0) && (item.contentStart == end || item.startsAboveOne)) {
                let ordered = item.ordered
                let markerEnd = item.markerEnd
                let contentStart = item.contentStart
                while let last = contentColumns.last, columns.marker < last { contentColumns.removeLast() }
                let depth = contentColumns.count
                contentColumns.append(columns.content)
                closeLine(blank: false, paragraph: contentStart < end)
                emptyItemOpen = contentStart == end
                if let opening = Self.fenceRun(at: contentStart, end: end, in: ns),
                   opening.marker == 0x7E || opening.infoHasNoBacktick {
                    fence = Fence(level: level, marker: opening.marker, length: opening.length,
                                  containerColumn: columns.content, owners: contentColumns.count)
                }
                return .item(depth: depth, whitespace: whitespace,
                             marker: NSRange(location: index, length: markerEnd - index),
                             markerGroup: NSRange(location: index, length: contentStart - index),
                             ordered: ordered, followsListLine: followsListLine)
            }
            closeLine(blank: false, paragraph: blockStart || paragraphOpen || paragraphContinuation)
            guard !contentColumns.isEmpty else { return .plain }
            return .continuation(ownerDepth: contentColumns.count - 1, whitespace: whitespace)
        }

        private static func isATXHeading(at start: Int, end: Int, in ns: NSString) -> Bool {
            var index = start
            while index < end, index - start < 7, ns.character(at: index) == 0x23 { index += 1 }
            let hashes = index - start
            guard hashes >= 1, hashes <= 6 else { return false }
            return index == end || ns.character(at: index) == 0x20 || ns.character(at: index) == 0x09
        }

        private static func itemMarker(at index: Int, end: Int, in ns: NSString) -> (ordered: Bool, markerEnd: Int, contentStart: Int, startsAboveOne: Bool)? {
            let first = ns.character(at: index)
            let ordered = !(first == 0x2D || first == 0x2A || first == 0x2B)
            var markerEnd = index
            var number = 0
            if ordered {
                while markerEnd < end, ns.character(at: markerEnd) >= 0x30, ns.character(at: markerEnd) <= 0x39 {
                    number = number * 10 + Int(ns.character(at: markerEnd) - 0x30)
                    markerEnd += 1
                }
            }
            markerEnd = min(end, markerEnd + 1)
            var contentStart = markerEnd
            while contentStart < end, ns.character(at: contentStart) == 0x20 || ns.character(at: contentStart) == 0x09 { contentStart += 1 }
            if contentStart - markerEnd > 4 { contentStart = min(end, markerEnd + 1) }
            return (ordered, markerEnd, contentStart, ordered && number != 1)
        }

        private static func fenceRun(at start: Int, end: Int, in ns: NSString) -> (marker: unichar, length: Int, bare: Bool, infoHasNoBacktick: Bool)? {
            guard start < end else { return nil }
            let marker = ns.character(at: start)
            guard marker == 0x60 || marker == 0x7E else { return nil }
            var index = start
            while index < end, ns.character(at: index) == marker { index += 1 }
            guard index - start >= 3 else { return nil }
            var bare = true
            var infoHasNoBacktick = true
            for position in index ..< end {
                let unit = ns.character(at: position)
                if unit != 0x20, unit != 0x09 { bare = false }
                if unit == 0x60 { infoHasNoBacktick = false }
            }
            return (marker, index - start, bare, infoHasNoBacktick)
        }
    }

    static func line(at location: Int, in ns: NSString, maximumLevel: Int = Int.max) -> Line? {
        guard location < ns.length else { return nil }
        let line = ns.lineRange(for: NSRange(location: location, length: 0))
        let lineEnd = NSMaxRange(line)
        var index = line.location
        var indent = 0
        while index < lineEnd, indent < 3, ns.character(at: index) == 0x20 || ns.character(at: index) == 0x09 {
            index += 1
            indent += 1
        }
        let markerStart = index
        var level = 0
        var cursor = index
        while cursor < lineEnd, level < maximumLevel, ns.character(at: cursor) == 0x3E {
            level += 1
            cursor += 1
            if cursor < lineEnd, ns.character(at: cursor) == 0x20 || ns.character(at: cursor) == 0x09 { cursor += 1 }
        }
        guard level > 0 else { return nil }
        var contentEnd = lineEnd
        while contentEnd > cursor {
            let last = ns.character(at: contentEnd - 1)
            guard last == 0x0A || last == 0x0D else { break }
            contentEnd -= 1
        }
        return Line(line: line, level: level,
                    markerRange: NSRange(location: markerStart, length: cursor - markerStart),
                    contentRange: NSRange(location: cursor, length: contentEnd - cursor),
                    tokenRange: NSRange(location: line.location, length: contentEnd - line.location))
    }

    static func line(at location: Int, in ns: NSString, role: QuoteLineRole?) -> Line? {
        if let role, role.isHTML, role.level > 0 { return line(at: location, in: ns, maximumLevel: role.level) }
        let marked = line(at: location, in: ns)
        guard let role, role.level > (marked?.level ?? 0), location < ns.length else { return marked }
        if let marked {
            return Line(line: marked.line, level: role.level, markerRange: marked.markerRange,
                        contentRange: marked.contentRange, tokenRange: marked.tokenRange)
        }
        let lineRange = ns.lineRange(for: NSRange(location: location, length: 0))
        var contentEnd = NSMaxRange(lineRange)
        while contentEnd > lineRange.location {
            let last = ns.character(at: contentEnd - 1)
            guard last == 0x0A || last == 0x0D else { break }
            contentEnd -= 1
        }
        let content = NSRange(location: lineRange.location, length: contentEnd - lineRange.location)
        return Line(line: lineRange, level: role.level, markerRange: NSRange(location: lineRange.location, length: 0),
                    contentRange: content, tokenRange: content)
    }

    static func runStart(beforeLineAt location: Int, in ns: NSString) -> Int {
        var start = location
        var linesRead = 0
        while start > 0, linesRead < 4096 {
            let previous = ns.lineRange(for: NSRange(location: start - 1, length: 0))
            guard line(at: previous.location, in: ns) != nil else { break }
            start = previous.location
            linesRead += 1
        }
        return start
    }

    static func restyleScope(ofEditedRange editedRange: NSRange, restyledThrough restyledEnd: Int, in ns: NSString, storage: NSAttributedString?,
                             blocks: [Block]? = nil) -> NSRange? {
        let length = ns.length
        guard length > 0, let storage else { return nil }
        let lastEditedLine = ns.lineRange(for: NSRange(location: min(max(editedRange.location, NSMaxRange(editedRange) - 1), length - 1), length: 0))
        let scopeStart = NSMaxRange(lastEditedLine)
        guard scopeStart < length, line(at: scopeStart, in: ns) != nil else { return nil }
        var tracker = Tracker()
        var cursor = runStart(beforeLineAt: scopeStart, in: ns)
        let htmlRoles = blocks.map { htmlRolesByLine(in: $0, from: cursor) } ?? [:]
        while cursor < scopeStart, let quote = line(at: cursor, in: ns, role: htmlRoles[cursor]) {
            _ = tracker.advance(quote, in: ns, html: htmlRoles[cursor])
            cursor = NSMaxRange(quote.line)
        }
        func drawnWithCurrentState(_ location: Int) -> Bool {
            guard location < storage.length else { return false }
            return storage.attribute(.quoteListState, at: location, effectiveRange: nil) as? String == tracker.signature
        }
        guard scopeStart < restyledEnd || !drawnWithCurrentState(scopeStart) else { return nil }
        cursor = scopeStart
        var linesRead = 0
        while linesRead < 4096, let quote = line(at: cursor, in: ns, role: htmlRoles[cursor]) {
            _ = tracker.advance(quote, in: ns, html: htmlRoles[cursor])
            cursor = NSMaxRange(quote.line)
            linesRead += 1
            if line(at: cursor, in: ns) == nil || (cursor >= restyledEnd && drawnWithCurrentState(cursor)) { break }
        }
        return NSRange(location: scopeStart, length: cursor - scopeStart)
    }

    static func htmlRolesByLine(in blocks: [Block], from location: Int) -> [Int: QuoteLineRole] {
        var low = 0
        var high = blocks.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if blocks[middle].range.location <= location { low = middle } else { high = middle - 1 }
        }
        var roles: [Int: QuoteLineRole] = [:]
        var index = low
        while index < blocks.count, index - low < 64 {
            let block = blocks[index]
            if block.kind == .blockquote {
                for role in block.quoteLines ?? [] where role.isHTML { roles[role.location] = role }
            } else if block.kind != .blank, block.range.location > location {
                break
            }
            index += 1
        }
        return roles
    }

    static func inlineSegments(in block: NSRange, scopedRanges: [NSRange]?, ns: NSString, roles: [QuoteLineRole]? = nil) -> [NSRange] {
        var htmlRoles: [Int: QuoteLineRole] = [:]
        for role in roles ?? [] where role.isHTML { htmlRoles[role.location] = role }
        let blockEnd = min(NSMaxRange(block), ns.length)
        guard block.location < blockEnd else { return [] }
        var segments: [NSRange] = []
        var segmentStart = block.location
        var tracker = Tracker()
        var previousBlank = false
        var cursor = block.location
        while cursor < blockEnd {
            let lineRange = ns.lineRange(for: NSRange(location: cursor, length: 0))
            cursor = min(NSMaxRange(lineRange), blockEnd)
            let htmlRole = htmlRoles[lineRange.location]
            guard let quote = line(at: lineRange.location, in: ns, role: htmlRole) else {
                previousBlank = false
                continue
            }
            let insideFenceBefore = tracker.isInsideFence
            let step = tracker.advance(quote, in: ns, html: htmlRole)
            if tracker.lineIsCode {
                if segmentStart < lineRange.location {
                    segments.append(NSRange(location: segmentStart, length: lineRange.location - segmentStart))
                }
                segmentStart = cursor
                previousBlank = false
                continue
            }
            var blank = false
            var startsTopLevel = false
            switch step {
            case .blank: blank = true
            case .plain: startsTopLevel = true
            case let .item(depth, _, _, _, _, _): startsTopLevel = depth == 0
            case .continuation: break
            }
            if !insideFenceBefore, startsTopLevel, lineRange.location > block.location, previousBlank {
                segments.append(NSRange(location: segmentStart, length: lineRange.location - segmentStart))
                segmentStart = lineRange.location
            }
            previousBlank = blank
        }
        if segmentStart < blockEnd {
            segments.append(NSRange(location: segmentStart, length: blockEnd - segmentStart))
        }
        guard let scopedRanges else { return segments }
        return segments.filter { segment in scopedRanges.contains { NSIntersectionRange($0, segment).length > 0 } }
    }

    private static func isThematicBreak(from start: Int, to end: Int, in ns: NSString) -> Bool {
        var mark: unichar = 0
        var count = 0
        for index in start ..< end {
            let unit = ns.character(at: index)
            if unit == 0x20 || unit == 0x09 { continue }
            guard unit == 0x2D || unit == 0x2A || unit == 0x5F else { return false }
            if mark != 0, mark != unit { return false }
            mark = unit
            count += 1
        }
        return count >= 3
    }
}
