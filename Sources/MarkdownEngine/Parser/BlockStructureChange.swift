import Foundation

enum BlockStructureChange {
    static func changedRange(from previous: [Block], to current: [Block], lengthDelta: Int, documentLength: Int) -> NSRange? {
        guard lengthDelta != Int.min, !previous.isEmpty || !current.isEmpty else { return nil }
        let sharedCount = min(previous.count, current.count)
        var prefix = 0
        while prefix < sharedCount, previous[prefix] == current[prefix] { prefix += 1 }
        if prefix == previous.count, prefix == current.count { return nil }
        var suffix = 0
        while suffix < sharedCount - prefix {
            let old = previous[previous.count - 1 - suffix]
            let new = current[current.count - 1 - suffix]
            guard old.kind == new.kind, old.range.length == new.range.length,
                  old.range.location + lengthDelta == new.range.location,
                  shiftedItemStartsEqual(old.itemStarts, new.itemStarts, lengthDelta: lengthDelta),
                  QuoteLineRoles.shiftedEqual(old.quoteLines, new.quoteLines, lengthDelta: lengthDelta),
                  shiftedRangesEqual(old.htmlRanges, new.htmlRanges, lengthDelta: lengthDelta) else { break }
            suffix += 1
        }
        let previousMiddle = prefix ..< previous.count - suffix
        let currentMiddle = prefix ..< current.count - suffix
        if previousMiddle.count == 1, currentMiddle.count == 1 {
            let old = previous[prefix]
            let new = current[prefix]
            if old.kind == new.kind, old.range.location == new.range.location,
               old.range.length + lengthDelta == new.range.length {
                let quoteRange = old.quoteLines == nil && new.quoteLines == nil ? nil
                    : QuoteLineRoles.changedRange(from: old.quoteLines, to: new.quoteLines, lengthDelta: lengthDelta, block: new.range)
                let htmlRange = changedHTMLRange(from: old.htmlRanges, to: new.htmlRanges, lengthDelta: lengthDelta, block: new.range)
                var itemRange: NSRange?
                if let oldStarts = old.itemStarts, let newStarts = new.itemStarts {
                    itemRange = changedItemRange(from: oldStarts, to: newStarts, lengthDelta: lengthDelta, block: new.range)
                }
                return [quoteRange, htmlRange, itemRange].compactMap { $0 }.reduce(nil as NSRange?) { union, range in
                    union.map { NSUnionRange($0, range) } ?? range
                }
            }
        }
        var start = Int.max
        var end = Int.min
        if let first = currentMiddle.first {
            start = min(start, current[first].range.location)
            end = max(end, NSMaxRange(current[currentMiddle.last!].range))
        }
        if let first = previousMiddle.first {
            start = min(start, previous[first].range.location)
            end = max(end, NSMaxRange(previous[previousMiddle.last!].range) + lengthDelta)
        }
        if start == Int.max {
            let anchor = prefix < current.count ? current[prefix].range.location : documentLength
            start = anchor
            end = anchor
        }
        start = max(0, min(start, documentLength))
        end = max(start, min(end, documentLength))
        return NSRange(location: start, length: end - start)
    }

    private static func shiftedRangesEqual(_ old: [NSRange]?, _ new: [NSRange]?, lengthDelta: Int) -> Bool {
        guard let old, let new else { return old == nil && new == nil }
        guard old.count == new.count else { return false }
        for index in old.indices where old[index].location + lengthDelta != new[index].location || old[index].length != new[index].length { return false }
        return true
    }

    private static func changedHTMLRange(from old: [NSRange]?, to new: [NSRange]?, lengthDelta: Int, block: NSRange) -> NSRange? {
        let old = old ?? []
        let new = new ?? []
        guard old != new else { return nil }
        let newSet = Set(new)
        func kept(_ range: NSRange) -> Bool { newSet.contains(range) || newSet.contains(NSRange(location: range.location + lengthDelta, length: range.length)) }
        let oldSet = Set(old)
        let shiftedOldSet = Set(old.map { NSRange(location: $0.location + lengthDelta, length: $0.length) })
        var start = Int.max
        var end = Int.min
        for range in new where !oldSet.contains(range) && !shiftedOldSet.contains(range) {
            start = min(start, range.location)
            end = max(end, NSMaxRange(range))
        }
        for range in old where !kept(range) {
            start = min(start, range.location, range.location + lengthDelta)
            end = max(end, NSMaxRange(range), NSMaxRange(range) + lengthDelta)
        }
        guard start <= end else { return nil }
        let blockEnd = NSMaxRange(block)
        start = max(block.location, min(start, blockEnd))
        end = max(start, min(end, blockEnd))
        return NSRange(location: start, length: end - start)
    }

    private static func shiftedItemStartsEqual(_ old: [Int]?, _ new: [Int]?, lengthDelta: Int) -> Bool {
        guard let old, let new else { return old == nil && new == nil }
        guard old.count == new.count else { return false }
        for index in old.indices where old[index] + lengthDelta != new[index] { return false }
        return true
    }

    private static func changedItemRange(from old: [Int], to new: [Int], lengthDelta: Int, block: NSRange) -> NSRange? {
        let shared = min(old.count, new.count)
        var prefix = 0
        while prefix < shared, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < shared - prefix, old[old.count - 1 - suffix] + lengthDelta == new[new.count - 1 - suffix] { suffix += 1 }
        if old.count == new.count, prefix + suffix == old.count { return nil }
        var start = NSMaxRange(block)
        if prefix < new.count { start = min(start, new[prefix]) }
        if prefix < old.count { start = min(start, old[prefix], old[prefix] + lengthDelta) }
        start = max(block.location, prefix > 0 ? max(start, new[prefix - 1]) : start)
        let end = max(suffix > 0 ? new[new.count - suffix] : NSMaxRange(block), min(NSMaxRange(block), start + 1))
        return NSRange(location: start, length: end - start)
    }
}
