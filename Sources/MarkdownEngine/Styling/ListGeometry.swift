import CoreText
import Foundation
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

extension NSAttributedString.Key {
    static let listDepth = NSAttributedString.Key("MarkdownListDepth")
}

enum ListGeometry {

    static let bulletGlyphs = ["•", "◦", "▪"]

    struct Columns: Equatable {
        let marker: Int
        let content: Int
    }

    private static let space: unichar = 0x20
    private static let tab: unichar = 0x09
    private static let lineFeed: unichar = 0x0A
    private static let carriageReturn: unichar = 0x0D
    private static let tabSize = 4
    private static let initialBackwardWindow = 8192

    static func markerColumnWidth(for font: NSFont, style: ListStyle) -> CGFloat {
        font.pointSize * style.markerColumnWidthInEms
    }

    static func nestingIndent(for font: NSFont, style: ListStyle) -> CGFloat {
        font.pointSize * style.nestingIndentInEms
    }

    static func bulletGlyph(depth: Int) -> String {
        bulletGlyphs[depth % bulletGlyphs.count]
    }

    final class BulletShape {
        let path: CGPath
        let advance: CGFloat
        let ascender: CGFloat
        let descender: CGFloat

        init(path: CGPath, advance: CGFloat, ascender: CGFloat, descender: CGFloat) {
            self.path = path
            self.advance = advance
            self.ascender = ascender
            self.descender = descender
        }
    }

    private static let bulletShapes = NSCache<NSString, BulletShape>()

    static func bulletShape(depth: Int, for font: NSFont, style: ListStyle) -> BulletShape? {
        let size = font.pointSize * style.bulletScale
        let glyphText = bulletGlyph(depth: depth)
        let key = "\(style.bulletFontName) \(size) \(glyphText)" as NSString
        if let cached = bulletShapes.object(forKey: key) { return cached }
        let primary = CTFontCreateWithName(style.bulletFontName as CFString, size, nil)
        let utf16 = Array(glyphText.utf16)
        let shapeFont = CTFontCreateForString(primary, glyphText as CFString, CFRange(location: 0, length: utf16.count))
        var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
        guard CTFontGetGlyphsForCharacters(shapeFont, utf16, &glyphs, utf16.count), let glyph = glyphs.first,
              let path = CTFontCreatePathForGlyph(shapeFont, glyph, nil) else { return nil }
        var advance = CGSize.zero
        CTFontGetAdvancesForGlyphs(shapeFont, .horizontal, [glyph], &advance, 1)
        let shape = BulletShape(path: path, advance: advance.width, ascender: CTFontGetAscent(primary), descender: -CTFontGetDescent(primary))
        bulletShapes.setObject(shape, forKey: key)
        return shape
    }

    static func columns(ofLineAt lineStart: Int, in ns: NSString) -> Columns? {
        let end = min(ns.length, lineStart + 64)
        guard lineStart < end else { return nil }
        var units = [unichar](repeating: 0, count: end - lineStart)
        ns.getCharacters(&units, range: NSRange(location: lineStart, length: end - lineStart))
        return units.withUnsafeBufferPointer { columns(at: 0, end: $0.count, in: $0) }
    }

    private static func isLineBreak(_ unit: unichar) -> Bool {
        unit == lineFeed || unit == carriageReturn
    }

    private static func columns(at start: Int, end: Int, in units: UnsafeBufferPointer<unichar>) -> Columns? {
        var index = start
        var column = 0
        while index < end {
            let unit = units[index]
            if unit == space {
                column += 1
            } else if unit == tab {
                column += tabSize - column % tabSize
            } else {
                break
            }
            index += 1
        }
        guard index < end else { return nil }
        let markerColumn = column
        let first = units[index]
        if first == 0x2D || first == 0x2A || first == 0x2B {
            index += 1
            column += 1
        } else {
            var digits = 0
            while index < end, digits < 9, units[index] >= 0x30, units[index] <= 0x39 {
                index += 1
                column += 1
                digits += 1
            }
            guard digits > 0, index < end, units[index] == 0x2E || units[index] == 0x29 else { return nil }
            index += 1
            column += 1
        }
        let markerEnd = column
        guard index < end, !isLineBreak(units[index]) else { return Columns(marker: markerColumn, content: markerEnd + 1) }
        guard units[index] == space || units[index] == tab else { return nil }
        while index < end {
            let unit = units[index]
            if unit == space {
                column += 1
            } else if unit == tab {
                column += tabSize - column % tabSize
            } else {
                break
            }
            index += 1
        }
        let atLineEnd = index >= end || isLineBreak(units[index])
        return Columns(marker: markerColumn, content: atLineEnd || column - markerEnd > 4 ? markerEnd + 1 : column)
    }

    private static func isContentLineOutsideLists(_ start: Int, end: Int, in units: UnsafeBufferPointer<unichar>) -> Bool {
        guard start < end else { return false }
        let first = units[start]
        return first != space && first != tab && !isLineBreak(first)
    }

    static func ancestorContentColumns(above lineStart: Int, in ns: NSString, itemStarts: ListItemStarts? = nil) -> [Int] {
        var window = initialBackwardWindow
        while true {
            let windowStart = max(0, lineStart - window)
            var units = [unichar](repeating: 0, count: lineStart - windowStart)
            if !units.isEmpty {
                ns.getCharacters(&units, range: NSRange(location: windowStart, length: lineStart - windowStart))
            }
            let result: [Int]? = units.withUnsafeBufferPointer { buffer in
                var lines: [Columns] = []
                var cursor = buffer.count
                while cursor > 0 {
                    var end = cursor
                    if end > 0, buffer[end - 1] == lineFeed { end -= 1 }
                    if end > 0, buffer[end - 1] == carriageReturn { end -= 1 }
                    var start = end
                    while start > 0, !isLineBreak(buffer[start - 1]) { start -= 1 }
                    if start == 0, windowStart > 0 { return nil }
                    cursor = start
                    if let itemStarts, !itemStarts.startsItem(lineFrom: windowStart + start, to: windowStart + end + 1) {
                        if columns(at: start, end: end, in: buffer) != nil { continue }
                        if isContentLineOutsideLists(start, end: end, in: buffer) { break }
                        continue
                    }
                    if let columns = columns(at: start, end: end, in: buffer) {
                        lines.append(columns)
                        if columns.marker == 0 { break }
                    } else if isContentLineOutsideLists(start, end: end, in: buffer) {
                        break
                    }
                }
                var stack: [Int] = []
                for columns in lines.reversed() {
                    while let last = stack.last, columns.marker < last { stack.removeLast() }
                    stack.append(columns.content)
                }
                return stack
            }
            if let result { return result }
            window *= 4
        }
    }

    static func depth(ofItemLineAt lineStart: Int, in ns: NSString, itemStarts: ListItemStarts? = nil) -> Int {
        guard let columns = columns(ofLineAt: lineStart, in: ns), columns.marker > 0 else { return 0 }
        var stack = ancestorContentColumns(above: lineStart, in: ns, itemStarts: itemStarts)
        while let last = stack.last, columns.marker < last { stack.removeLast() }
        return stack.count
    }

    static func depths(blocks: [BlockNode], ns: NSString, itemStarts: ListItemStarts? = nil) -> [Int: Int] {
        var result: [Int: Int] = [:]
        var stack: [Int]?
        var contiguousEnd: Int?
        for block in blocks {
            switch block {
            case .list(_, let items):
                for item in items {
                    if let end = contiguousEnd, item.range.location > end,
                       ns.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted, options: [],
                                           range: NSRange(location: end, length: item.range.location - end)).location != NSNotFound {
                        stack = nil
                    }
                    contiguousEnd = NSMaxRange(item.range)
                    guard !item.isContinuation, let columns = columns(ofLineAt: item.range.location, in: ns) else { continue }
                    var current = stack ?? (columns.marker == 0 ? [] : ancestorContentColumns(above: item.range.location, in: ns, itemStarts: itemStarts))
                    while let last = current.last, columns.marker < last { current.removeLast() }
                    result[item.marker.location] = current.count
                    current.append(columns.content)
                    stack = current
                }
            case .blank:
                break
            case .listCodeBlock(let range):
                if contiguousEnd != nil { contiguousEnd = NSMaxRange(range) }
            case .paragraph(_, let inlines) where inlines.isEmpty:
                break
            default:
                stack = nil
                contiguousEnd = nil
            }
        }
        return result
    }

    static func precedingContentLine(beforeEditedRange editedRange: NSRange, in ns: NSString) -> NSRange? {
        guard ns.length > 0 else { return nil }
        var cursor = ns.lineRange(for: NSRange(location: min(editedRange.location, ns.length - 1), length: 0)).location
        var linesRead = 0
        let nonWhitespace = CharacterSet.whitespacesAndNewlines.inverted
        while cursor > 0, linesRead < 64 {
            let line = ns.lineRange(for: NSRange(location: cursor - 1, length: 0))
            if ns.rangeOfCharacter(from: nonWhitespace, options: [], range: line).location != NSNotFound { return line }
            cursor = line.location
            linesRead += 1
        }
        return nil
    }

    static func ownedCodeScope(ofEditedRange editedRange: NSRange, in ns: NSString, blocks: [Block]) -> NSRange? {
        let length = ns.length
        guard length > 0, editedRange.location != NSNotFound, editedRange.location <= length else { return nil }
        let line = ns.lineRange(for: NSRange(location: min(editedRange.location, length - 1), length: 0))
        guard NSMaxRange(editedRange) <= NSMaxRange(line),
              let columns = columns(ofLineAt: line.location, in: ns),
              editedRange.location - line.location <= columns.content else { return nil }
        var low = 0
        var high = blocks.count
        while low < high {
            let middle = (low + high) / 2
            if NSMaxRange(blocks[middle].range) <= line.location { low = middle + 1 } else { high = middle }
        }
        let scopeStart = NSMaxRange(line)
        var scopeEnd = scopeStart
        var index = low + 1
        walk: while index < blocks.count {
            switch blocks[index].kind {
            case .listFencedCode: scopeEnd = NSMaxRange(blocks[index].range)
            case .blank: break
            default: break walk
            }
            index += 1
        }
        guard scopeEnd > scopeStart else { return nil }
        return NSRange(location: scopeStart, length: scopeEnd - scopeStart)
    }

    static func depthScope(ofEditedRange editedRange: NSRange, in ns: NSString, storage: NSAttributedString?,
                           itemStarts: ListItemStarts? = nil) -> NSRange? {
        let length = ns.length
        guard length > 0 else { return nil }
        let firstLine = ns.lineRange(for: NSRange(location: min(editedRange.location, length - 1), length: 0))
        let lastLine = ns.lineRange(for: NSRange(location: min(max(editedRange.location, NSMaxRange(editedRange) - 1), length - 1), length: 0))
        let tailStart = firstLine.location
        var units = [unichar](repeating: 0, count: length - tailStart)
        ns.getCharacters(&units, range: NSRange(location: tailStart, length: length - tailStart))
        var stack = ancestorContentColumns(above: firstLine.location, in: ns, itemStarts: itemStarts)
        var scopeEnd = NSMaxRange(lastLine)
        units.withUnsafeBufferPointer { buffer in
            var start = 0
            while start < buffer.count {
                var end = start
                while end < buffer.count, !isLineBreak(buffer[end]) { end += 1 }
                var next = end
                if next < buffer.count, buffer[next] == carriageReturn { next += 1 }
                if next < buffer.count, buffer[next] == lineFeed { next += 1 }
                let lineLocation = tailStart + start
                let inEditedLines = lineLocation < NSMaxRange(lastLine)
                let isItem = itemStarts?.startsItem(lineFrom: lineLocation, to: tailStart + next) ?? true
                if isItem, let columns = columns(at: start, end: end, in: buffer) {
                    if !inEditedLines, columns.marker == 0 { break }
                    while let last = stack.last, columns.marker < last { stack.removeLast() }
                    let depth = stack.count
                    stack.append(columns.content)
                    if !inEditedLines {
                        var markerIndex = start
                        while markerIndex < end, buffer[markerIndex] == space || buffer[markerIndex] == tab { markerIndex += 1 }
                        let markerLocation = tailStart + markerIndex
                        let stored = storage.flatMap { markerLocation < $0.length ? $0.attribute(.listDepth, at: markerLocation, effectiveRange: nil) as? Int : nil }
                        if stored != depth { scopeEnd = tailStart + next }
                    }
                } else if !inEditedLines, isItem || columns(at: start, end: end, in: buffer) == nil,
                          isContentLineOutsideLists(start, end: end, in: buffer) {
                    break
                }
                if next == start { break }
                start = next
            }
        }
        return NSRange(location: firstLine.location, length: scopeEnd - firstLine.location)
    }
}
