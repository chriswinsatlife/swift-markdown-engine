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
                  old.range.location + lengthDelta == new.range.location else { break }
            suffix += 1
        }
        let previousMiddle = prefix ..< previous.count - suffix
        let currentMiddle = prefix ..< current.count - suffix
        if previousMiddle.count == 1, currentMiddle.count == 1 {
            let old = previous[prefix]
            let new = current[prefix]
            if old.kind == new.kind, old.range.location == new.range.location,
               old.range.length + lengthDelta == new.range.length {
                return nil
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
}
