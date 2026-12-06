import Foundation

extension Array where Element == Block {
    var frontMatterRange: NSRange? {
        guard let first, first.kind == .frontMatter else { return nil }
        return first.range
    }
}

struct FrontMatterBlock: Equatable {
    let range: NSRange
    let openFence: NSRange
    let closeFence: NSRange
}

enum FrontMatter {

    private static let byteOrderMark: UInt16 = 0xFEFF
    private static let hyphen: UInt16 = 0x2D
    private static let plus: UInt16 = 0x2B
    private static let space: UInt16 = 0x20
    private static let tab: UInt16 = 0x09
    private static let lineFeed: UInt16 = 0x0A
    private static let carriageReturn: UInt16 = 0x0D

    static func block(in ns: NSString) -> FrontMatterBlock? {
        let length = ns.length
        guard length >= 7 else { return nil }
        let storage = UnsafeMutableBufferPointer<UInt16>.allocate(capacity: length)
        defer { storage.deallocate() }
        ns.getCharacters(storage.baseAddress!, range: NSRange(location: 0, length: length))
        return block(in: UnsafeBufferPointer(storage))
    }

    static func block(in units: UnsafeBufferPointer<UInt16>) -> FrontMatterBlock? {
        let length = units.count
        var start = 0
        if length > 0, units[0] == byteOrderMark { start = 1 }
        guard let open = fenceLine(at: start, in: units), open.terminated else { return nil }
        let marker = units[start]
        var lineStart = NSMaxRange(open.range)
        while lineStart < length {
            let line = self.line(at: lineStart, in: units)
            if let close = fenceLine(at: lineStart, in: units), units[lineStart] == marker {
                return FrontMatterBlock(
                    range: NSRange(location: 0, length: NSMaxRange(close.range)),
                    openFence: NSRange(location: start, length: open.contentLength),
                    closeFence: NSRange(location: lineStart, length: close.contentLength)
                )
            }
            guard line.terminated else { return nil }
            lineStart = NSMaxRange(line.range)
        }
        return nil
    }

    static func parts(of range: NSRange, in ns: NSString) -> FrontMatterBlock {
        let openStart = range.length > 0 && ns.character(at: range.location) == byteOrderMark ? range.location + 1 : range.location
        let closeLine = ns.lineRange(for: NSRange(location: max(range.location, NSMaxRange(range) - 1), length: 0))
        return FrontMatterBlock(
            range: range,
            openFence: NSRange(location: openStart, length: min(3, max(0, NSMaxRange(range) - openStart))),
            closeFence: NSRange(location: closeLine.location, length: min(3, max(0, NSMaxRange(range) - closeLine.location)))
        )
    }

    static func structureChanged(from previous: NSRange?, to current: NSRange?, editLocation: Int, delta: Int) -> Bool {
        switch (previous, current) {
        case (nil, nil):
            return false
        case let (previous?, current?):
            let previousEnd = NSMaxRange(previous)
            let expectedEnd = editLocation < previousEnd ? previousEnd + delta : previousEnd
            return NSMaxRange(current) != expectedEnd
        default:
            return true
        }
    }

    static func startsWithFence(_ units: [UInt16]) -> Bool {
        var start = 0
        if !units.isEmpty, units[0] == byteOrderMark { start = 1 }
        guard start + 3 <= units.count else { return false }
        let marker = units[start]
        return (marker == hyphen || marker == plus) && units[start + 1] == marker && units[start + 2] == marker
    }

    private static func fenceLine(at start: Int, in units: UnsafeBufferPointer<UInt16>) -> (range: NSRange, contentLength: Int, terminated: Bool)? {
        let length = units.count
        guard start + 3 <= length else { return nil }
        let marker = units[start]
        guard marker == hyphen || marker == plus, units[start + 1] == marker, units[start + 2] == marker else { return nil }
        var index = start + 3
        while index < length, units[index] == space || units[index] == tab { index += 1 }
        let line = self.line(at: start, in: units)
        guard index == line.contentEnd else { return nil }
        return (line.range, 3, line.terminated)
    }

    private static func line(at start: Int, in units: UnsafeBufferPointer<UInt16>) -> (range: NSRange, contentEnd: Int, terminated: Bool) {
        let length = units.count
        var index = start
        while index < length, units[index] != lineFeed, units[index] != carriageReturn { index += 1 }
        let contentEnd = index
        guard index < length else {
            return (NSRange(location: start, length: index - start), contentEnd, false)
        }
        index += units[index] == carriageReturn && index + 1 < length && units[index + 1] == lineFeed ? 2 : 1
        return (NSRange(location: start, length: index - start), contentEnd, true)
    }
}
