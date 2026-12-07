//
//  BlockScopedTokenizer.swift
//  MarkdownEngine
//
//  The live tokenization pipeline. For each block from `BlockParser`:
//  block-level tokens (heading, blockquote, table, block LaTeX, code) come from
//  `BlockLevelTokenizer` (hand scanners, no regex), while ALL inline tokens come
//  from the AST (`InlineParser` → `InlineASTAdapter`). Results are offset back
//  into document coordinates. Fenced-code blocks emit only their code-block
//  token (no inline markup inside).
//

import Foundation

extension MarkdownTokenizer {

    /// Per-block memo (substring → block-relative tokens): only the edited block re-parses, O(change). FIFO-capped, locked.
    private static let blockTokenLock = NSLock()
    private static var blockTokenCache: [String: [MarkdownToken]] = [:]
    private static var blockTokenOrder: [String] = []
    private static let blockTokenCacheCap = 4096

    // Document-level token memo: re-tokenize only the touched blocks; the rest shift by the delta.
    private static let tokensLock = NSLock()
    private static var cachedTokenChars: [unichar]?
    private static var cachedTokens: [MarkdownToken]?
    /// Registry fingerprint the memo was computed under — a different set of
    /// registered extensions yields different tokens for identical text.
    private static var cachedTokenFingerprint: String = ""

    /// The live tokenizer: block-level tokens + inline AST tokens; fenced code emits only its code-block token.
    static func parseTokensViaAST(in text: String, registry: ExtensionRegistry = .empty) -> [MarkdownToken] {
        let t0 = DispatchTime.now().uptimeNanoseconds
        defer {
            PerfTrace.note { "🗜️ tokenizer.static \(String(format: "%.2f", Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000))ms" }
        }
        let ns = text as NSString
        let newLen = ns.length
        var newChars = [unichar](repeating: 0, count: newLen)
        if newLen > 0 { ns.getCharacters(&newChars, range: NSRange(location: 0, length: newLen)) }

        let blocks = BlockParser.parse(text, utf16Chars: newChars, registry: registry)

        tokensLock.lock()
        let prevChars = cachedTokenFingerprint == registry.fingerprint ? cachedTokenChars : nil
        let prevTokens = cachedTokenFingerprint == registry.fingerprint ? cachedTokens : nil
        tokensLock.unlock()

        let result: [MarkdownToken]
        if let prevChars, let prevTokens {
            if let diff = BlockParser.scanDiff(old: prevChars, new: newChars) {
                result = incrementalTokens(oldChars: prevChars, prevTokens: prevTokens, newChars: newChars, blocks: blocks, ns: ns, diff: diff, registry: registry)?.tokens
                    ?? fullTokens(blocks: blocks, ns: ns, chars: newChars, registry: registry)
            } else {
                result = prevTokens   // identical text
            }
        } else {
            result = fullTokens(blocks: blocks, ns: ns, chars: newChars, registry: registry)
        }

        tokensLock.lock()
        cachedTokenChars = newChars; cachedTokens = result; cachedTokenFingerprint = registry.fingerprint
        tokensLock.unlock()
        return result
    }

    /// Adopt an externally computed parse (DocumentParseState publishes its
    /// per-keystroke result) so static-path callers hit instead of re-splicing
    /// against a one-keystroke-stale cache.
    static func seedCache(chars: [unichar], tokens: [MarkdownToken], fingerprint: String = "") {
        tokensLock.lock()
        cachedTokenChars = chars; cachedTokens = tokens; cachedTokenFingerprint = fingerprint
        tokensLock.unlock()
    }

    static func fullTokens(blocks: [Block], ns: NSString, chars: [unichar]? = nil, registry: ExtensionRegistry = .empty) -> [MarkdownToken] {
        var result: [MarkdownToken] = []
        for unit in tokenUnits(of: blocks, ns: ns, chars: chars) {
            appendUnitTokens(unit, ns: ns, registry: registry, to: &result)
        }
        return result
    }

    static func appendUnitTokens(_ unit: Block, ns: NSString, registry: ExtensionRegistry, to result: inout [MarkdownToken]) {
        let delta = unit.range.location
        let relTokens = cachedBlockTokens(kind: unit.kind, sub: ns.substring(with: unit.range), registry: registry)
        result.append(contentsOf: relTokens.map { $0.shifted(by: delta) })
    }

    static func tokensReusingUnchangedUnits(oldBlocks: [Block], oldChars: [unichar], prevTokens: [MarkdownToken],
                                            newBlocks: [Block], newChars: [unichar],
                                            ns: NSString, diff: BufferDiff, registry: ExtensionRegistry) -> [MarkdownToken] {
        let oldUnits = tokenUnits(of: oldBlocks, ns: nil, chars: oldChars)
        let newUnits = tokenUnits(of: newBlocks, ns: ns, chars: newChars)
        let delta = diff.delta
        var prefix = 0
        let shared = min(oldUnits.count, newUnits.count)
        while prefix < shared, oldUnits[prefix] == newUnits[prefix], NSMaxRange(newUnits[prefix].range) <= diff.changeStart {
            prefix += 1
        }
        var suffix = 0
        while suffix < shared - prefix {
            let old = oldUnits[oldUnits.count - 1 - suffix]
            let new = newUnits[newUnits.count - 1 - suffix]
            guard old.range.location >= diff.changeEndOld, old.kind == new.kind,
                  old.range.location + delta == new.range.location, old.range.length == new.range.length else { break }
            suffix += 1
        }
        let oldPrefixEnd = prefix > 0 ? NSMaxRange(oldUnits[prefix - 1].range) : 0
        let oldSuffixStart = suffix > 0 ? oldUnits[oldUnits.count - suffix].range.location : Int.max
        var result: [MarkdownToken] = []
        result.reserveCapacity(prevTokens.count + 8)
        for token in prevTokens where NSMaxRange(token.range) <= oldPrefixEnd && token.range.location < oldPrefixEnd {
            result.append(token)
        }
        if prefix <= newUnits.count - 1 - suffix {
            for index in prefix ... (newUnits.count - 1 - suffix) {
                appendUnitTokens(newUnits[index], ns: ns, registry: registry, to: &result)
            }
        }
        if suffix > 0 {
            for token in prevTokens where token.range.location >= oldSuffixStart {
                result.append(token.shifted(by: delta))
            }
        }
        return result
    }

    static func tokenUnits(of blocks: [Block], ns: NSString?, chars: [unichar]?) -> [Block] {
        var units: [Block] = []
        units.reserveCapacity(blocks.count)
        for block in blocks {
            guard block.kind == .list, let starts = block.itemStarts, starts.count > 1 else {
                units.append(block)
                continue
            }
            appendListItemUnits(of: block, starts: starts, ns: ns, chars: chars, to: &units)
        }
        return units
    }

    private static func appendListItemUnits(of block: Block, starts: [Int], ns: NSString?, chars: [unichar]?, to units: inout [Block]) {
        func character(_ index: Int) -> unichar {
            if let chars { return chars[index] }
            return ns?.character(at: index) ?? 0x0A
        }
        let blockStart = block.range.location
        let blockEnd = NSMaxRange(block.range)
        func spaceIndent(before start: Int) -> (lineStart: Int, columns: Int)? {
            var lineStart = start
            while lineStart > blockStart, character(lineStart - 1) == 0x20 || character(lineStart - 1) == 0x09 { lineStart -= 1 }
            if lineStart > blockStart {
                let previous = character(lineStart - 1)
                guard previous == 0x0A || previous == 0x0D else { return nil }
            }
            var columns = 0
            var index = lineStart
            while index < blockEnd {
                let current = character(index)
                if current == 0x09 { return nil }
                guard current == 0x20 else { break }
                columns += 1
                index += 1
            }
            return columns <= 3 ? (lineStart, columns) : nil
        }
        guard let firstStart = starts.first, firstStart >= blockStart,
              let firstIndent = spaceIndent(before: firstStart), firstIndent.lineStart == blockStart else {
            units.append(block)
            return
        }
        var segmentStart = blockStart
        for start in starts where start > blockStart && start < blockEnd {
            guard let indent = spaceIndent(before: start), indent.columns == firstIndent.columns,
                  indent.lineStart > segmentStart else { continue }
            units.append(Block(kind: .list, range: NSRange(location: segmentStart, length: indent.lineStart - segmentStart)))
            segmentStart = indent.lineStart
        }
        units.append(Block(kind: .list, range: NSRange(location: segmentStart, length: blockEnd - segmentStart)))
    }

    /// Reuse prefix/suffix tokens (suffix shifted) and re-tokenize only touched blocks,
    /// against a precomputed change region; nil to fall back to full.
    static func incrementalTokens(oldChars o: [unichar], prevTokens: [MarkdownToken], newChars n: [unichar], blocks: [Block], ns: NSString, diff: BufferDiff, registry: ExtensionRegistry = .empty) -> (tokens: [MarkdownToken], retok: Int)? {
        let oldLen = o.count, newLen = n.count
        guard oldLen > 0, newLen > 0, !blocks.isEmpty else { return nil }

        let delta = diff.delta
        let changeStart = diff.changeStart, changeEndNew = diff.changeEndNew
        guard changeStart >= 0, diff.changeEndOld <= oldLen, changeEndNew <= newLen,
              changeStart <= diff.changeEndOld, changeStart <= changeEndNew else { return nil }

        // A fence/block-LaTeX/extension delimiter can pair with a distant partner and ripple far → full tokenization.
        let fences = registry.blockEntries.map(\.fenceChars)
        if BlockParser.hasBlockDelimiter(o, changeStart, diff.changeEndOld, fences: fences)
            || BlockParser.hasBlockDelimiter(n, changeStart, changeEndNew, fences: fences) { return nil }

        // New blocks touching the changed char range [changeStart, changeEndNew].
        // Blocks tile in order → the touching set is one contiguous run;
        // binary search replaces the O(#blocks) full scan per keystroke.
        var lo = 0, hi = blocks.count - 1
        while lo < hi {                       // first block ending >= changeStart
            let m = (lo + hi) / 2
            if NSMaxRange(blocks[m].range) >= changeStart { hi = m } else { lo = m + 1 }
        }
        var first = lo
        lo = 0; hi = blocks.count - 1
        while lo < hi {                       // last block starting <= changeEndNew
            let m = (lo + hi + 1) / 2
            if blocks[m].range.location <= changeEndNew { lo = m } else { hi = m - 1 }
        }
        let last = lo
        // Validate the run actually touches (mirrors the old filter exactly).
        if first > last || blocks[first].range.location > changeEndNew || NSMaxRange(blocks[last].range) < changeStart {
            return delta == 0 ? (prevTokens, 0) : nil
        }
        lo = first
        hi = last

        // Widen the window until no previous token straddles either cut (a block's extent can change in place).
        var expanded = true
        while expanded {
            expanded = false
            for t in prevTokens {
                let cutStart = blocks[lo].range.location
                if t.range.location < cutStart, NSMaxRange(t.range) > cutStart {
                    while lo > 0, blocks[lo].range.location > t.range.location { lo -= 1; expanded = true }
                }
                let cutEndOld = NSMaxRange(blocks[hi].range) - delta
                if t.range.location < cutEndOld, NSMaxRange(t.range) > cutEndOld {
                    while hi < blocks.count - 1, NSMaxRange(blocks[hi].range) - delta < NSMaxRange(t.range) { hi += 1; expanded = true }
                }
            }
        }

        let regionStart = blocks[lo].range.location
        let regionEndOld = NSMaxRange(blocks[hi].range) - delta

        var result: [MarkdownToken] = []
        for t in prevTokens where NSMaxRange(t.range) <= regionStart { result.append(t) }   // prefix, unchanged
        for unit in tokenUnits(of: Array(blocks[lo...hi]), ns: ns, chars: n) {             // changed window, retokenized
            appendUnitTokens(unit, ns: ns, registry: registry, to: &result)
        }
        for t in prevTokens where t.range.location >= regionEndOld { result.append(t.shifted(by: delta)) }  // suffix, shifted
        return (result, hi - lo + 1)
    }

    /// Cached block-relative tokens for `sub` (computed on miss); a pure memo over
    /// the token logic. The key carries the registry fingerprint — the same text
    /// tokenizes differently under a different extension set.
    static func cachedBlockTokens(kind: BlockKind, sub: String, registry: ExtensionRegistry = .empty) -> [MarkdownToken] {
        if kind == .frontMatter || kind == .htmlBlock { return [] }
        let key = registry.fingerprint.isEmpty ? sub : registry.fingerprint + "\u{1F}" + sub
        blockTokenLock.lock()
        if let cached = blockTokenCache[key] {
            blockTokenLock.unlock()
            return cached
        }
        blockTokenLock.unlock()

        let blockLevel = BlockLevelTokenizer.tokens(for: kind, in: sub as NSString, registry: registry)
        // Fenced code is opaque — no inline markup inside it. Extension blocks
        // parse inlines over their CONTENT only (the fence lines are syntax —
        // a `$x$` in the info string must not become a latex token).
        let inline: [MarkdownToken]
        if kind == .fencedCode || kind == .listFencedCode {
            inline = []
        } else if case .ext = kind, let block = blockLevel.first {
            let ns = sub as NSString
            let content = block.contentRange
            inline = content.length > 0
                ? InlineASTAdapter.tokens(from: InlineParser.parse(ns, range: content, registry: registry))
                : []
        } else if kind == .blockquote {
            let ns = sub as NSString
            inline = QuoteListGeometry.inlineSegments(in: NSRange(location: 0, length: ns.length), scopedRanges: nil, ns: ns)
                .flatMap { segment in
                    cachedQuoteSegmentInlineTokens(ns.substring(with: segment), registry: registry).map { $0.shifted(by: segment.location) }
                }
        } else {
            inline = InlineASTAdapter.tokens(from: InlineParser.parse(sub, registry: registry))
        }
        let computed = blockLevel + inline

        blockTokenLock.lock()
        if blockTokenCache[key] == nil {
            blockTokenCache[key] = computed
            blockTokenOrder.append(key)
            if blockTokenOrder.count > blockTokenCacheCap {
                blockTokenCache[blockTokenOrder.removeFirst()] = nil
            }
        }
        blockTokenLock.unlock()
        return computed
    }

    private static func cachedQuoteSegmentInlineTokens(_ segment: String, registry: ExtensionRegistry) -> [MarkdownToken] {
        let key = "\u{1E}" + registry.fingerprint + "\u{1F}" + segment
        blockTokenLock.lock()
        if let cached = blockTokenCache[key] {
            blockTokenLock.unlock()
            return cached
        }
        blockTokenLock.unlock()
        let computed = InlineASTAdapter.tokens(from: InlineParser.parse(segment, registry: registry))
        blockTokenLock.lock()
        if blockTokenCache[key] == nil {
            blockTokenCache[key] = computed
            blockTokenOrder.append(key)
            if blockTokenOrder.count > blockTokenCacheCap {
                blockTokenCache[blockTokenOrder.removeFirst()] = nil
            }
        }
        blockTokenLock.unlock()
        return computed
    }
}

private extension MarkdownToken {
    /// Returns a copy with every range moved forward by `delta` UTF-16 units.
    func shifted(by delta: Int) -> MarkdownToken {
        func move(_ r: NSRange) -> NSRange {
            NSRange(location: r.location + delta, length: r.length)
        }
        return MarkdownToken(
            kind: kind,
            range: move(range),
            contentRange: move(contentRange),
            markerRanges: markerRanges.map(move)
        )
    }
}
