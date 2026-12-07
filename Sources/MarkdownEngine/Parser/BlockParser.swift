//
//  BlockParser.swift
//  MarkdownEngine
//
//  Phase 1 of the regex→AST refactor: the block-structure pass. Splits the
//  document into a flat, gap-free (tiling) sequence of blocks following the
//  CommonMark two-phase model — block structure first, inline content later.
//  Inline parsing happens per inline-bearing block in a separate step.
//
//  Ranges are absolute UTF-16 NSRanges into the source (the editor is
//  NSTextView / TextKit-2 based, so UTF-16 offsets are the native currency).
//  Storing relative widths (green-tree style, for cheap incremental reparse)
//  is a deliberate Phase 3 concern and intentionally deferred here.
//
//  Line classification mirrors the recognition the current regex tokenizer /
//  styler perform, so block ranges line up with today's tokens:
//    • heading        — headingRegex        `^\s*#{1,6} +…`
//    • thematic break — styler HR pattern   `^\s*(-{3,}|\*{3,}|_{3,})\s*$`
//    • fenced code    — codeBlockRegex       opening/closing ``` line
//    • blockquote     — blockquoteRegex     `^[ \t]{0,3}(>…)`
//

import Foundation

/// The block-level classification of a run of lines.
enum BlockKind: Equatable {
    case paragraph       // inline-bearing
    case heading         // single ATX line (`# …`), inline-bearing content
    case blockquote      // consecutive `>` lines, inline-bearing per line
    case list            // consecutive list-item lines (`-`/`*`/`+` or `1.`/`1)`)
    case fencedCode      // ```…``` — opaque (no inline parsing inside)
    case listFencedCode
    case htmlBlock
    case blockLatex      // $$…$$ — opaque
    case table           // GFM table — opaque (rendered as a unit)
    case thematicBreak   // `---` / `***` / `___` — produces no token today
    case blank           // blank / whitespace-only line(s) — separator
    case frontMatter
    case ext(String)     // extension-supplied fenced block (id), inline-bearing content
}

/// One block; `range` is the absolute UTF-16 span of its lines, tiling with no gaps.
struct Block: Equatable {
    let kind: BlockKind
    let range: NSRange
    var itemStarts: [Int]? = nil
    var quoteLines: [QuoteLineRole]? = nil
    var htmlRanges: [NSRange]? = nil
}

/// A resolved contiguous change between two buffer states, in UTF-16 units.
/// `changeStart ..< changeEndOld` in the old buffer was replaced by
/// `changeStart ..< changeEndNew` in the new one. The region may be wider
/// than the minimal diff — splice logic only requires containment.
struct BufferDiff {
    let changeStart: Int
    let changeEndOld: Int
    let changeEndNew: Int
    let delta: Int
}

enum BlockParser {

    private static let cacheLock = NSLock()
    private static var cachedChars: [unichar]?     // UTF-16 buffer of the last parse
    private static var cachedBlocks: [Block]?
    /// Registry fingerprint the memo was computed under — extension fences
    /// change the block structure of identical text.
    private static var cachedFingerprint: String = ""

    /// Splits `text` into gap-free tiling blocks; memoizes the last parse so both per-keystroke callers share one line-scan.
    /// Pass `utf16Chars` when the caller already extracted the buffer (must match `text`).
    static func parse(_ text: String, utf16Chars: [unichar]? = nil, registry: ExtensionRegistry = .empty) -> [Block] {
        let textNS = text as NSString
        let newLen = textNS.length
        let newChars: [unichar]
        if let utf16Chars, utf16Chars.count == newLen {
            newChars = utf16Chars
        } else {
            var buffer = [unichar](repeating: 0, count: newLen)
            if newLen > 0 { textNS.getCharacters(&buffer, range: NSRange(location: 0, length: newLen)) }
            newChars = buffer
        }

        cacheLock.lock()
        let prevChars = cachedFingerprint == registry.fingerprint ? cachedChars : nil
        let prevBlocks = cachedFingerprint == registry.fingerprint ? cachedBlocks : nil
        cacheLock.unlock()

        if let prevChars, let prevBlocks {
            // Identical text → memcmp hit (the scan below would walk O(doc)).
            if equalBuffers(prevChars, newChars) { return prevBlocks }
            if let diff = scanDiff(old: prevChars, new: newChars),
               let (incr, _) = incrementalParse(oldChars: prevChars, oldBlocks: prevBlocks, newChars: newChars, newNS: textNS, diff: diff, registry: registry) {
                cacheLock.lock(); cachedChars = newChars; cachedBlocks = incr; cachedFingerprint = registry.fingerprint; cacheLock.unlock()
                return incr
            }
        }

        let blocks = computeBlocks(text, registry: registry)
        cacheLock.lock(); cachedChars = newChars; cachedBlocks = blocks; cachedFingerprint = registry.fingerprint; cacheLock.unlock()
        return blocks
    }

    /// Adopt an externally computed parse (DocumentParseState publishes its
    /// per-keystroke result) so static-path callers — the restyle's
    /// DocumentAST.parse above all — take the memcmp hit instead of
    /// re-splicing against a one-keystroke-stale cache.
    static func seedCache(chars: [unichar], blocks: [Block], fingerprint: String = "") {
        cacheLock.lock(); cachedChars = chars; cachedBlocks = blocks; cachedFingerprint = fingerprint; cacheLock.unlock()
    }

    private static func equalBuffers(_ a: [unichar], _ b: [unichar]) -> Bool {
        guard a.count == b.count else { return false }
        if a.isEmpty { return true }
        return a.withUnsafeBytes { ap in
            b.withUnsafeBytes { bp in memcmp(ap.baseAddress!, bp.baseAddress!, ap.count) == 0 }
        }
    }

    /// Common prefix/suffix scan; nil when the buffers are identical.
    static func scanDiff(old: [unichar], new: [unichar]) -> BufferDiff? {
        let oldLen = old.count, newLen = new.count
        var p = 0
        let maxPre = min(oldLen, newLen)
        while p < maxPre, old[p] == new[p] { p += 1 }
        if p == oldLen, oldLen == newLen { return nil }
        var s = 0
        let maxSuf = maxPre - p
        while s < maxSuf, old[oldLen - 1 - s] == new[newLen - 1 - s] { s += 1 }
        return BufferDiff(changeStart: p, changeEndOld: oldLen - s, changeEndNew: newLen - s, delta: newLen - oldLen)
    }

    /// Does any LINE touched by `[lo, hi)` contain a `$$` or ``` that can ripple?
    /// Line-expanded, not just ±3 around the edit: block delimiters are
    /// line-classified with a TRIMMED prefix (`isBlockLatexOpen`), so editing
    /// the leading whitespace of an indented `$$` opener flips the pairing
    /// from arbitrarily far away from the literal `$$`. The boundary walk is
    /// capped; hitting the cap reports a delimiter (conservative full parse).
    static func hasBlockDelimiter(_ buf: [unichar], _ lo: Int, _ hi: Int, fences: [[unichar]] = []) -> Bool {
        let cap = 4096
        var start = max(0, lo - 3)
        var steps = 0
        while start > 0, buf[start - 1] != 0x0A, buf[start - 1] != 0x0D {
            start -= 1
            steps += 1
            if steps > cap { return true }
        }
        var end = min(buf.count, hi + 3)
        steps = 0
        while end < buf.count, buf[end] != 0x0A, buf[end] != 0x0D {
            end += 1
            steps += 1
            if steps > cap { return true }
        }
        var i = start
        while i < end {
            if buf[i] == 0x24 {                                          // $
                if i + 1 < end, buf[i + 1] == 0x24 { return true }       // $$
            } else if buf[i] == 0x60, i + 2 < end, buf[i + 1] == 0x60, buf[i + 2] == 0x60 {
                return true                                              // ```
            }
            // Extension fences pair with a distant partner exactly like ``` —
            // an edit touching one must force the full reparse too.
            for fence in fences where !fence.isEmpty && buf[i] == fence[0] {
                if i + fence.count <= end {
                    var match = true
                    for (k, u) in fence.enumerated() where buf[i + k] != u { match = false; break }
                    if match { return true }
                }
            }
            i += 1
        }
        return false
    }

    /// Splice-parse against a precomputed change region (descriptor- or scan-derived):
    /// reparse the affected block window, splice between untouched prefix/suffix; nil to fall back to full.
    static func incrementalParse(oldChars o: [unichar], oldBlocks: [Block], newChars n: [unichar], newNS: NSString, diff: BufferDiff, registry: ExtensionRegistry = .empty) -> (blocks: [Block], window: Int)? {
        guard !registry.blockEntries.isEmpty else { return nil }
        guard !oldBlocks.isEmpty else { return nil }
        let oldLen = o.count, newLen = n.count
        guard oldLen > 0, newLen > 0 else { return nil }
        if FrontMatter.startsWithFence(o) || FrontMatter.startsWithFence(n) { return nil }

        let delta = diff.delta
        let changeStart = diff.changeStart
        let changeEnd = diff.changeEndOld       // [changeStart, changeEnd) in old
        guard changeStart >= 0, changeEnd <= oldLen, diff.changeEndNew <= newLen,
              changeStart <= changeEnd, changeStart <= diff.changeEndNew else { return nil }

        // A fence/block-LaTeX/extension delimiter in the edit can pair with a distant partner → full reparse.
        let fences = registry.blockEntries.map(\.fenceChars)
        if hasBlockDelimiter(o, changeStart, changeEnd, fences: fences)
            || hasBlockDelimiter(n, changeStart, diff.changeEndNew, fences: fences) {
            return nil
        }

        // 2. Affected old-block window (±1 block margin for merges/splits).
        // Blocks tile the document in order — binary search instead of the
        // linear walks that cost O(#blocks) per keystroke in large documents.
        var lo = 0, hi = oldBlocks.count - 1
        while lo < hi {                       // last block starting <= changeStart
            let m = (lo + hi + 1) / 2
            if oldBlocks[m].range.location <= changeStart { lo = m } else { hi = m - 1 }
        }
        let firstIdx = lo
        lo = 0; hi = oldBlocks.count - 1
        while lo < hi {                       // first block ending >= changeEnd
            let m = (lo + hi) / 2
            if NSMaxRange(oldBlocks[m].range) >= changeEnd { hi = m } else { lo = m + 1 }
        }
        let lastIdx = lo
        let winFirst = max(0, min(firstIdx, lastIdx) - 1)
        let winLast = min(oldBlocks.count - 1, max(firstIdx, lastIdx) + 1)

        // 3. Opaque multi-line blocks (fences / block LaTeX) in the window are
        // fine for INTERIOR edits: the window contains each block wholly, the
        // ±3 delimiter guard above already bailed on any edit that creates,
        // destroys, or touches a ``` / $$ pairing, and an edit that UN-closes
        // a block (trailing chars on its closer line) makes the reparsed block
        // reach the window end — caught by the trailing guard below. Typing
        // inside a code block used to fall back to a full O(doc) reparse on
        // every keystroke because of an unconditional bail here.

        // 4. Window → new-text range (window start is before the edit → unchanged).
        let winStart = oldBlocks[winFirst].range.location
        let winEndNew = NSMaxRange(oldBlocks[winLast].range) + delta
        guard winStart >= 0, winEndNew >= winStart, winEndNew <= newLen else { return nil }

        // 5. Reparse just the window substring, shift to absolute new coords.
        let windowText = newNS.substring(with: NSRange(location: winStart, length: winEndNew - winStart))
        let reparsed = computeBlocks(windowText, registry: registry, documentStart: winStart == 0).map { $0.shifted(by: winStart) }
        // A trailing fence/latex/extension block reaching the window end might continue past it.
        if let last = reparsed.last, NSMaxRange(last.range) >= winEndNew {
            switch last.kind {
            case .fencedCode, .listFencedCode, .blockLatex, .ext, .htmlBlock: return nil
            case .paragraph:
                // The edit may have dissolved the separator that used to end
                // this paragraph (backspace-joining two paragraphs): if the
                // suffix ALSO starts with a paragraph, the two would need to
                // MERGE — a full parse never yields adjacent paragraphs. The
                // splice can't merge across the cut, so fall back.
                if winLast + 1 < oldBlocks.count, oldBlocks[winLast + 1].kind == .paragraph {
                    return nil
                }
            case .list:
                if winLast + 1 < oldBlocks.count, oldBlocks[winLast + 1].kind == .paragraph {
                    let followingStart = oldBlocks[winLast + 1].range.location + delta
                    let followingLine = newNS.substring(with: newNS.lineRange(for: NSRange(location: followingStart, length: 0)))
                    if isListContinuation(followingLine, registry: registry) { return nil }
                }
            default: break
            }
        }

        // 6. Splice: prefix (unchanged) + reparsed window + suffix (shifted).
        var result: [Block] = []
        result.append(contentsOf: oldBlocks[0..<winFirst])
        result.append(contentsOf: reparsed)
        if winLast + 1 < oldBlocks.count {
            result.append(contentsOf: oldBlocks[(winLast + 1)...].map { $0.shifted(by: delta) })
        }

        // 7. Validate gap-free tiling of [0, newLen); else full reparse.
        var cursor = 0
        for b in result {
            if b.range.location != cursor { return nil }
            cursor = NSMaxRange(b.range)
        }
        guard cursor == newLen else { return nil }
        return (result, reparsed.count)
    }

    static func computeBlocks(_ text: String, registry: ExtensionRegistry = .empty, documentStart: Bool = true) -> [Block] {
        registry.blockEntries.isEmpty
            ? syntaxTreeBlocks(text, registry: registry, documentStart: documentStart)
            : computeLegacyBlocks(text, registry: registry, documentStart: documentStart)
    }

    static func computeLegacyBlocks(_ text: String, registry: ExtensionRegistry = .empty, documentStart: Bool = true) -> [Block] {
        let nsText = text as NSString
        let length = nsText.length
        guard length > 0 else { return [] }
        let frontMatter = documentStart ? FrontMatter.block(in: nsText) : nil

        // 1. Slice into physical lines (each includes its trailing newline).
        var lines: [NSRange] = []
        var cursor = frontMatter.map { NSMaxRange($0.range) } ?? 0
        while cursor < length {
            let r = nsText.lineRange(for: NSRange(location: cursor, length: 0))
            lines.append(r)
            cursor = NSMaxRange(r)
        }

        func lineText(_ i: Int) -> String { nsText.substring(with: lines[i]) }

        /// Line index of the fence closing a code block opened at `start`; nil when unclosed.
        func fenceCloseIndex(from start: Int) -> Int? {
            var scan = start + 1
            while scan < lines.count {
                if isFence(lineText(scan)) { return scan }
                scan += 1
            }
            return nil
        }

        /// Line index of the `$$` closing a block-LaTeX run opened at `start`; nil if none.
        func blockLatexCloseIndex(from start: Int) -> Int? {
            let open = lineText(start).trimmingCharacters(in: .whitespacesAndNewlines)
            if open.dropFirst(2).contains("$$") { return start }
            var j = start + 1
            while j < lines.count { if lineText(j).contains("$$") { return j }; j += 1 }
            return nil
        }

        // 2. Classify + group.
        var blocks: [Block] = []
        if let frontMatter { blocks.append(Block(kind: .frontMatter, range: frontMatter.range)) }
        var i = 0
        while i < lines.count {
            let line = lineText(i)

            if isBlank(line) {
                var end = i
                while end + 1 < lines.count, isBlank(lineText(end + 1)) { end += 1 }
                blocks.append(Block(kind: .blank, range: union(lines[i...end])))
                i = end + 1

            } else if isFence(line), let end = fenceCloseIndex(from: i) {
                blocks.append(Block(kind: .fencedCode, range: union(lines[i...end])))
                i = end + 1

            } else if isThematicBreak(line) {
                blocks.append(Block(kind: .thematicBreak, range: lines[i]))
                i += 1

            } else if isHeading(line) {
                blocks.append(Block(kind: .heading, range: lines[i]))
                i += 1

            } else if isBlockquote(line) {
                var end = i
                while end + 1 < lines.count, isBlockquote(lineText(end + 1)) { end += 1 }
                blocks.append(Block(kind: .blockquote, range: union(lines[i...end])))
                i = end + 1

            } else if isListItem(line) {
                // Consecutive list-item lines form one list block; per-item detail is parsed in DocumentAST.
                var end = i
                while end + 1 < lines.count {
                    let next = lineText(end + 1)
                    guard isListItem(next) || isListContinuation(next, registry: registry) else { break }
                    end += 1
                }
                blocks.append(Block(kind: .list, range: union(lines[i...end])))
                i = end + 1

            } else if isTableRow(line), i + 1 < lines.count, isTableSeparator(lineText(i + 1)) {
                // GFM table: a `|…|` header, a `|-…-|` separator, then data rows.
                var end = i + 1
                while end + 1 < lines.count, isTableRow(lineText(end + 1)) { end += 1 }
                blocks.append(Block(kind: .table, range: union(lines[i...end])))
                i = end + 1

            } else if isBlockLatexOpen(line), let end = blockLatexCloseIndex(from: i) {
                // Block LaTeX `$$…$$` — a single line or a `$$`-delimited run.
                blocks.append(Block(kind: .blockLatex, range: union(lines[i...end])))
                i = end + 1

            } else if let entry = registry.blockEntry(opening: line) {
                // Extension fenced block: consume through the closing fence
                // line (or to EOF if none) — mirrors ``` semantics. Built-ins
                // classify first, so a fence colliding with a built-in line
                // form never reaches here.
                var end = lines.count - 1
                var scan = i + 1
                while scan < lines.count {
                    if lineText(scan).hasPrefix(entry.fence) { end = scan; break }
                    scan += 1
                }
                blocks.append(Block(kind: .ext(entry.id), range: union(lines[i...end])))
                i = end + 1

            } else {
                // Paragraph: merge consecutive plain (non-blank, non-special) lines.
                var end = i
                while end + 1 < lines.count {
                    let next = lineText(end + 1)
                    if isBlank(next) || isThematicBreak(next)
                        || isHeading(next) || isBlockquote(next) || isListItem(next) { break }
                    // A table (row + separator), a CLOSED code fence, a
                    // block-LaTeX run, or an extension fence interrupts it —
                    // an unclosed opener stays part of the paragraph.
                    if isFence(next), fenceCloseIndex(from: end + 1) != nil { break }
                    if isTableRow(next), end + 2 < lines.count, isTableSeparator(lineText(end + 2)) { break }
                    if isBlockLatexOpen(next), blockLatexCloseIndex(from: end + 1) != nil { break }
                    if registry.blockEntry(opening: next) != nil { break }
                    end += 1
                }
                blocks.append(Block(kind: .paragraph, range: union(lines[i...end])))
                i = end + 1
            }
        }
        return blocks
    }

    // MARK: - Line classification

    private static func isBlank(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// An opening or closing fence line: starts with three backticks.
    private static func isFence(_ line: String) -> Bool {
        line.hasPrefix("```")
    }

    /// `^\s*(-{3,}|\*{3,}|_{3,})\s*$` — a solid run of 3+ of one of `- * _`.
    private static func isThematicBreak(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 3, let first = t.first,
              first == "-" || first == "*" || first == "_" else { return false }
        return t.allSatisfy { $0 == first }
    }

    /// `^\s*#{1,6} +…` — 1–6 hashes after optional indent, then at least one space.
    private static func isHeading(_ line: String) -> Bool {
        var rest = Substring(line).drop { $0 == " " || $0 == "\t" }
        var hashes = 0
        while let c = rest.first, c == "#" { hashes += 1; rest = rest.dropFirst() }
        guard (1...6).contains(hashes) else { return false }
        return rest.first == " "
    }

    /// `^[ \t]{0,3}>…` — up to 3 leading spaces/tabs, then a `>`.
    private static func isBlockquote(_ line: String) -> Bool {
        var rest = Substring(line)
        var indent = 0
        while indent < 3, let c = rest.first, c == " " || c == "\t" {
            rest = rest.dropFirst(); indent += 1
        }
        return rest.first == ">"
    }

    /// A list-item line: optional indent, a bullet (`-`/`*`/`+`) or ordered marker (`1.`/`1)`), then a space/tab.
    static func isListItem(_ line: String) -> Bool {
        var rest = Substring(line).drop { $0 == " " || $0 == "\t" }
        guard let first = rest.first else { return false }
        if first == "-" || first == "*" || first == "+" {
            rest = rest.dropFirst()
        } else if first.isNumber {
            var digits = 0
            while let c = rest.first, c.isNumber, digits < 9 { rest = rest.dropFirst(); digits += 1 }
            guard let d = rest.first, d == "." || d == ")" else { return false }
            rest = rest.dropFirst()
        } else {
            return false
        }
        // A space/tab must follow the marker — a bare `-`/`*`/`1.` stays literal (pre-AST bullet behavior).
        guard let after = rest.first else { return false }
        return after == " " || after == "\t"
    }

    static func isListContinuation(_ line: String, registry: ExtensionRegistry = .empty) -> Bool {
        guard let first = line.first, first == " " || first == "\t" else { return false }
        return !isBlank(line) && !isListItem(line) && !isHeading(line) && !isBlockquote(line)
            && !isThematicBreak(line) && !isTableRow(line) && !isBlockLatexOpen(line)
            && registry.blockEntry(opening: line) == nil
    }

    /// A GFM table row: `^[ \t]*\|.+\|[ \t]*$` — outer pipes, content between.
    private static func isTableRow(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count >= 3 && t.hasPrefix("|") && t.hasSuffix("|")
    }

    /// A GFM table separator: `^[ \t]*\|[- \t:|]+\|[ \t]*$` — only `- : |` + ws inside.
    private static func isTableSeparator(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 3, t.hasPrefix("|"), t.hasSuffix("|") else { return false }
        let middle = t.dropFirst().dropLast()
        return !middle.isEmpty && middle.allSatisfy {
            $0 == "-" || $0 == ":" || $0 == "|" || $0 == " " || $0 == "\t"
        }
    }

    /// A block-LaTeX opener: a line whose content starts with `$$`.
    private static func isBlockLatexOpen(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("$$")
    }

    private static func union(_ ranges: ArraySlice<NSRange>) -> NSRange {
        let lo = ranges.first!.location
        let hi = NSMaxRange(ranges.last!)
        return NSRange(location: lo, length: hi - lo)
    }
}

private extension Block {
    /// A copy with the range moved by `d` UTF-16 units.
    func shifted(by d: Int) -> Block {
        Block(kind: kind, range: NSRange(location: range.location + d, length: range.length), itemStarts: itemStarts?.map { $0 + d },
              quoteLines: quoteLines?.map { $0.shifted(by: d) },
              htmlRanges: htmlRanges?.map { NSRange(location: $0.location + d, length: $0.length) })
    }
}

extension BlockParser {
    static func listLineEditBlocks(oldChars o: [unichar], oldBlocks: [Block], newChars n: [unichar], diff: BufferDiff) -> [Block]? {
        let changeStart = diff.changeStart
        guard !oldBlocks.isEmpty, changeStart >= 0, diff.changeEndOld <= o.count, diff.changeEndNew <= n.count,
              changeStart <= diff.changeEndOld, changeStart <= diff.changeEndNew,
              diff.changeEndNew - diff.changeEndOld == diff.delta else { return nil }
        for index in changeStart ..< diff.changeEndOld where !isListLineEditCharacter(o[index]) { return nil }
        for index in changeStart ..< diff.changeEndNew where !isListLineEditCharacter(n[index]) { return nil }
        guard let oldLine = listItemLine(o, containing: changeStart), changeStart > oldLine.contentStart,
              let newLine = listItemLine(n, containing: changeStart), newLine.contentStart == oldLine.contentStart,
              newLine.lineStart == oldLine.lineStart, newLine.lineEnd == oldLine.lineEnd + diff.delta else { return nil }
        var low = 0, high = oldBlocks.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if oldBlocks[middle].range.location <= oldLine.lineStart { low = middle } else { high = middle - 1 }
        }
        let owner = oldBlocks[low]
        guard owner.kind == .list, owner.range.location <= oldLine.lineStart, oldLine.lineEnd <= NSMaxRange(owner.range), owner.htmlRanges == nil else { return nil }
        var blocks = Array(oldBlocks[..<low])
        blocks.reserveCapacity(oldBlocks.count)
        blocks.append(Block(kind: .list, range: NSRange(location: owner.range.location, length: owner.range.length + diff.delta),
                            itemStarts: owner.itemStarts?.map { $0 >= diff.changeEndOld ? $0 + diff.delta : $0 }))
        blocks.append(contentsOf: oldBlocks[(low + 1)...].map { $0.shifted(by: diff.delta) })
        return blocks
    }

    static func listItemLinesEditBlocks(oldChars o: [unichar], oldBlocks: [Block], newChars n: [unichar], diff: BufferDiff) -> [Block]? {
        let changeStart = diff.changeStart
        guard !oldBlocks.isEmpty, changeStart > 0, diff.changeEndOld <= o.count, diff.changeEndNew <= n.count,
              changeStart <= diff.changeEndOld, changeStart <= diff.changeEndNew,
              diff.changeEndNew - diff.changeEndOld == diff.delta else { return nil }
        var windowStart = changeStart
        while windowStart > 0, o[windowStart - 1] != 0x0A { windowStart -= 1 }
        guard windowStart > 0 else { return nil }
        var oldWindowEnd = diff.changeEndOld
        while oldWindowEnd < o.count, o[oldWindowEnd] != 0x0A { oldWindowEnd += 1 }
        guard oldWindowEnd < o.count else { return nil }
        oldWindowEnd += 1
        let newWindowEnd = oldWindowEnd + diff.delta
        guard newWindowEnd > windowStart, newWindowEnd <= n.count else { return nil }
        var low = 0, high = oldBlocks.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if oldBlocks[middle].range.location <= windowStart { low = middle } else { high = middle - 1 }
        }
        let owner = oldBlocks[low]
        let blockEnd = NSMaxRange(owner.range)
        guard owner.kind == .list, let starts = owner.itemStarts, owner.range.location < windowStart, oldWindowEnd < blockEnd, owner.htmlRanges == nil else { return nil }
        var previousStart = windowStart - 1
        while previousStart > 0, o[previousStart - 1] != 0x0A { previousStart -= 1 }
        guard previousStart >= owner.range.location,
              let previous = simpleListLine(o, from: previousStart), case let .item(previousMarker, indent, marker, true) = previous.shape,
              let after = simpleListLine(o, from: oldWindowEnd), case let .item(afterMarker, afterIndent, afterMarkerKey, true) = after.shape,
              afterIndent == indent, afterMarkerKey == marker, after.lineEnd < blockEnd,
              sortedContains(starts, previousMarker), sortedContains(starts, afterMarker) else { return nil }
        var windowStarts: [Int] = []
        var previousIsParagraph = true
        var lineStart = windowStart
        while lineStart < newWindowEnd {
            guard let line = simpleListLine(n, from: lineStart), line.lineEnd < newWindowEnd else { return nil }
            switch line.shape {
            case .continuation:
                guard previousIsParagraph else { return nil }
            case let .item(markerStart, lineIndent, lineMarker, hasContent):
                guard lineIndent == indent, lineMarker == marker else { return nil }
                windowStarts.append(markerStart)
                previousIsParagraph = hasContent
            }
            lineStart = line.lineEnd + 1
        }
        guard lineStart == newWindowEnd else { return nil }
        var itemStarts = starts.filter { $0 < windowStart }
        itemStarts.append(contentsOf: windowStarts)
        itemStarts.append(contentsOf: starts.filter { $0 >= oldWindowEnd }.map { $0 + diff.delta })
        var blocks = Array(oldBlocks[..<low])
        blocks.reserveCapacity(oldBlocks.count)
        blocks.append(Block(kind: .list, range: NSRange(location: owner.range.location, length: owner.range.length + diff.delta), itemStarts: itemStarts))
        blocks.append(contentsOf: oldBlocks[(low + 1)...].map { $0.shifted(by: diff.delta) })
        return blocks
    }

    private enum SimpleListLineShape {
        case item(markerStart: Int, indent: Int, marker: unichar, hasContent: Bool)
        case continuation
    }

    private static func simpleListLine(_ units: [unichar], from lineStart: Int) -> (shape: SimpleListLineShape, lineEnd: Int)? {
        var lineEnd = lineStart
        while lineEnd < units.count, units[lineEnd] != 0x0A { lineEnd += 1 }
        guard lineEnd < units.count else { return nil }
        var index = lineStart
        while index < lineEnd, units[index] == 0x20 { index += 1 }
        guard index < lineEnd else { return nil }
        let indent = index - lineStart
        func isLetter(_ unit: unichar) -> Bool { (0x41 ... 0x5A).contains(unit) || (0x61 ... 0x7A).contains(unit) }
        func restIsSafe(from start: Int) -> Bool {
            for position in start ..< lineEnd where !isListLineEditCharacter(units[position]) { return false }
            return true
        }
        let first = units[index]
        if isLetter(first) {
            return restIsSafe(from: index) ? (.continuation, lineEnd) : nil
        }
        let markerStart = index
        let marker: unichar
        if first == 0x2D || first == 0x2A || first == 0x2B {
            marker = first
            index += 1
        } else {
            var digits = 0
            while index < lineEnd, (0x30 ... 0x39).contains(units[index]), digits < 10 { index += 1; digits += 1 }
            guard (1 ... 9).contains(digits), index < lineEnd, units[index] == 0x2E || units[index] == 0x29 else { return nil }
            marker = units[index]
            index += 1
        }
        if index == lineEnd || (index + 1 == lineEnd && units[index] == 0x20) {
            return (.item(markerStart: markerStart, indent: indent, marker: marker, hasContent: false), lineEnd)
        }
        guard units[index] == 0x20, isLetter(units[index + 1]), restIsSafe(from: index + 1) else { return nil }
        return (.item(markerStart: markerStart, indent: indent, marker: marker, hasContent: true), lineEnd)
    }

    private static func sortedContains(_ values: [Int], _ value: Int) -> Bool {
        var low = 0, high = values.count
        while low < high {
            let middle = (low + high) / 2
            if values[middle] < value { low = middle + 1 } else { high = middle }
        }
        return low < values.count && values[low] == value
    }

    private static func isListLineEditCharacter(_ unit: unichar) -> Bool {
        switch unit {
        case 0x41 ... 0x5A, 0x61 ... 0x7A, 0x30 ... 0x39, 0x20, 0x2E, 0x2C, 0x3B, 0x3A, 0x21, 0x3F, 0x27, 0x22, 0x28, 0x29, 0x2F: return true
        default: return false
        }
    }

    private static func listItemLine(_ units: [unichar], containing location: Int) -> (lineStart: Int, contentStart: Int, lineEnd: Int)? {
        var lineStart = min(location, units.count)
        while lineStart > 0, units[lineStart - 1] != 0x0A, units[lineStart - 1] != 0x0D { lineStart -= 1 }
        var lineEnd = min(location, units.count)
        while lineEnd < units.count, units[lineEnd] != 0x0A, units[lineEnd] != 0x0D { lineEnd += 1 }
        for index in lineStart ..< lineEnd {
            switch units[index] {
            case 0x0B, 0x0C, 0x85, 0x2028, 0x2029, 0x3C, 0x3E, 0x7C, 0x24: return nil
            default: continue
            }
        }
        var index = lineStart
        while index < lineEnd, units[index] == 0x20 || units[index] == 0x09 { index += 1 }
        guard index < lineEnd else { return nil }
        let marker = units[index]
        if marker == 0x2D || marker == 0x2A || marker == 0x2B {
            index += 1
        } else {
            var digits = 0
            while index < lineEnd, (0x30 ... 0x39).contains(units[index]), digits < 10 { index += 1; digits += 1 }
            guard (1 ... 9).contains(digits), index < lineEnd, units[index] == 0x2E || units[index] == 0x29 else { return nil }
            index += 1
        }
        let markerEnd = index
        while index < lineEnd, units[index] == 0x20 || units[index] == 0x09 { index += 1 }
        guard index > markerEnd, index < lineEnd else { return nil }
        let first = units[index]
        guard (0x41 ... 0x5A).contains(first) || (0x61 ... 0x7A).contains(first) else { return nil }
        return (lineStart, index, lineEnd)
    }
}
