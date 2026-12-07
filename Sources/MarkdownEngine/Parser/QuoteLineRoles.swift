import Foundation

struct QuoteLineRole: Equatable {
    enum Kind: Equatable {
        case continuation
        case atxHeading
        case setextText
        case setextUnderline
        case htmlStart
        case html
    }

    var location: Int
    let level: Int
    let kind: Kind
    let headingLevel: Int
    var htmlOffset: Int = 0

    var isHeading: Bool { kind == .atxHeading || kind == .setextText || kind == .setextUnderline }
    var isHTML: Bool { kind == .htmlStart || kind == .html }

    func shifted(by delta: Int) -> QuoteLineRole {
        QuoteLineRole(location: location + delta, level: level, kind: kind, headingLevel: headingLevel, htmlOffset: htmlOffset)
    }
}

enum QuoteLineRoles {
    static func roles(in block: NSRange, headings: inout ArraySlice<QuoteHeadingRecord>, continuations: inout ArraySlice<QuoteContinuationRecord>,
                      html: inout ArraySlice<QuoteHTMLRecord>,
                      offset: Int, lines: [NSRange], lineIndex: (Int) -> Int, units: UnsafeBufferPointer<UInt16>) -> [QuoteLineRole]? {
        let end = NSMaxRange(block)
        var roles: [QuoteLineRole] = []
        while let heading = headings.first, heading.range.location + offset < end {
            headings = headings.dropFirst()
            let start = heading.range.location + offset
            guard start >= block.location else { continue }
            let first = lineIndex(start)
            let last = max(first, lineIndex(max(start, NSMaxRange(heading.range) + offset - 1)))
            let setext = units[start] != 0x23
            for index in first ... last {
                let kind: QuoteLineRole.Kind = !setext ? .atxHeading : index == last && last > first ? .setextUnderline : .setextText
                roles.append(QuoteLineRole(location: lines[index].location, level: heading.depth, kind: kind, headingLevel: heading.level))
            }
        }
        var htmlRoles: [QuoteLineRole] = []
        while let record = html.first, record.range.location + offset < end {
            html = html.dropFirst()
            let start = record.range.location + offset
            guard start >= block.location else { continue }
            let recordEnd = min(end, NSMaxRange(record.range) + offset)
            let first = lineIndex(start)
            var last = max(first, lineIndex(max(start, recordEnd - 1)))
            while last > first, onlyQuoteSyntax(from: lines[last].location, to: min(recordEnd, NSMaxRange(lines[last])), units: units) { last -= 1 }
            for index in first ... last {
                htmlRoles.append(QuoteLineRole(location: lines[index].location, level: record.depth, kind: index == first ? .htmlStart : .html,
                                               headingLevel: 0, htmlOffset: index == first ? start - lines[index].location : 0))
            }
        }
        var lazy: [QuoteLineRole] = []
        while let continuation = continuations.first, continuation.lineStart + offset < end {
            continuations = continuations.dropFirst()
            let start = continuation.lineStart + offset
            guard start >= block.location else { continue }
            lazy.append(QuoteLineRole(location: start, level: continuation.depth, kind: .continuation, headingLevel: 0))
        }
        if htmlRoles.isEmpty, lazy.isEmpty { return roles.isEmpty ? nil : roles }
        if roles.isEmpty, htmlRoles.isEmpty { return lazy }
        if roles.isEmpty, lazy.isEmpty { return htmlRoles }
        var taken = Set(roles.map(\.location))
        for role in htmlRoles + lazy where !taken.contains(role.location) {
            roles.append(role)
            taken.insert(role.location)
        }
        roles.sort { $0.location < $1.location }
        return roles
    }

    private static func onlyQuoteSyntax(from start: Int, to end: Int, units: UnsafeBufferPointer<UInt16>) -> Bool {
        var index = start
        while index < end {
            let unit = units[index]
            guard unit == 0x20 || unit == 0x09 || unit == 0x3E || UTF16Lines.isLineTerminator(unit) else { return false }
            index += 1
        }
        return true
    }
    static func shiftedEqual(_ old: [QuoteLineRole]?, _ new: [QuoteLineRole]?, lengthDelta: Int) -> Bool {
        guard let old, let new else { return old == nil && new == nil }
        guard old.count == new.count else { return false }
        for index in old.indices where old[index].shifted(by: lengthDelta) != new[index] { return false }
        return true
    }

    static func changedRange(from old: [QuoteLineRole]?, to new: [QuoteLineRole]?, lengthDelta: Int, block: NSRange) -> NSRange? {
        let old = old ?? []
        let new = new ?? []
        let shared = min(old.count, new.count)
        var prefix = 0
        while prefix < shared, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < shared - prefix, old[old.count - 1 - suffix].shifted(by: lengthDelta) == new[new.count - 1 - suffix] { suffix += 1 }
        if old.count == new.count, prefix + suffix == old.count { return nil }
        var start = Int.max
        var finish = Int.min
        for role in new[prefix ..< new.count - suffix] {
            start = min(start, role.location)
            finish = max(finish, role.location)
        }
        for role in old[prefix ..< old.count - suffix] {
            start = min(start, role.location, role.location + lengthDelta)
            finish = max(finish, role.location, role.location + lengthDelta)
        }
        let blockEnd = NSMaxRange(block)
        start = max(block.location, min(start, blockEnd))
        finish = max(start, min(finish + 1, blockEnd))
        return NSRange(location: start, length: finish - start)
    }

    static func roles(for block: NSRange, in blocks: [Block]) -> [QuoteLineRole] {
        var low = 0
        var high = blocks.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if blocks[middle].range.location <= block.location { low = middle } else { high = middle - 1 }
        }
        guard low < blocks.count, blocks[low].range.location == block.location, blocks[low].kind == .blockquote else { return [] }
        return blocks[low].quoteLines ?? []
    }
}
