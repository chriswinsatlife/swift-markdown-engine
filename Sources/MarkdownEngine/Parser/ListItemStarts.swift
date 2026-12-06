import Foundation

struct ListItemStarts {
    let starts: [Int]

    static func collect(from blocks: [Block]) -> ListItemStarts? {
        var starts: [Int] = []
        for block in blocks where block.kind == .list {
            guard let itemStarts = block.itemStarts else { return nil }
            starts.append(contentsOf: itemStarts)
        }
        return ListItemStarts(starts: starts)
    }

    func startsItem(_ line: NSRange) -> Bool {
        var low = 0
        var high = starts.count
        while low < high {
            let middle = (low + high) / 2
            if starts[middle] < line.location { low = middle + 1 } else { high = middle }
        }
        return low < starts.count && starts[low] < NSMaxRange(line)
    }

    func startsItem(lineFrom start: Int, to end: Int) -> Bool {
        startsItem(NSRange(location: start, length: max(0, end - start)))
    }
}
