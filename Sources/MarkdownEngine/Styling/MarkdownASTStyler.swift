//
//  MarkdownASTStyler.swift
//  MarkdownEngine
//
//  Phase 2.5 — the AST-native styler. Walks the document AST and emits
//  [StyledRange], COMPOSING attributes on descent: a heading sets a large bold
//  font, descending into bold adds the bold trait (keeping the size), into
//  italic adds italic — so nested/combined inline styles stack instead of
//  overwriting each other (the flaw in the flat 18-pass styler, e.g. the
//  shrinking bold in `# **n*o*des**`).
//
//  Built incrementally behind the existing styler; not wired until complete
//  and visually verified. Covered so far: heading/paragraph/blockquote blocks;
//  inline emphasis (font composition), strikethrough, inline code, markdown
//  links, wiki links. Still TODO: images, image embeds, inline LaTeX, escapes,
//  autolinks, marker-shrinking, paragraph styles, code/table/latex blocks,
//  bullets, task checkboxes, horizontal rules.
//

#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import Foundation

enum MarkdownASTStyler {

    static func styleAttributes(
        text: String,
        fontName: String,
        fontSize: CGFloat,
        caretLocation: Int = -1,
        selection: NSRange? = nil,
        wikiLinkIDProvider: @escaping (NSRange) -> String? = { _ in nil },
        scopedRanges: [NSRange]? = nil,
        precomputedBlocks: [Block]? = nil,
        configuration: MarkdownEditorConfiguration = .default
    ) -> [StyledRange] {
        let baseFont = NSFont.named(fontName, size: fontSize) ?? .systemFont(ofSize: fontSize)
        let baseLineHeight = ceil(baseFont.ascender - baseFont.descender + baseFont.leading)
        let baseParagraphSpacing = ceil(baseLineHeight * configuration.paragraph.spacingFactor)
        let codeFontSize = round(fontSize * configuration.codeBlock.fontSizeScale)
        let hiddenSize = configuration.markers.hiddenMarkerFontSize
        let ns = text as NSString
        let codeFont = configuration.services.syntaxHighlighter.codeFont(size: codeFontSize)
        let codeLineHeight = ceil(codeFont.ascender - codeFont.descender + codeFont.leading)
        let codePara = NSMutableParagraphStyle()
        codePara.lineBreakMode = .byCharWrapping
        codePara.lineSpacing = 0
        codePara.paragraphSpacingBefore = configuration.codeBlock.paragraphSpacing
        codePara.paragraphSpacing = configuration.codeBlock.paragraphSpacing
        codePara.headIndent = configuration.codeBlock.horizontalIndent
        codePara.firstLineHeadIndent = configuration.codeBlock.horizontalIndent
        codePara.tailIndent = -configuration.codeBlock.horizontalIndent
        codePara.minimumLineHeight = codeLineHeight
        codePara.maximumLineHeight = codeLineHeight
        // precomputed=0 ⇒ the document is parsed a SECOND time here (the rebuild already parsed it).
        // Ahead of `ctx` because the ordered-list display numbers are derived from these blocks.
        let sourceBlocks = precomputedBlocks ?? BlockParser.parse(text, registry: configuration.extensionRegistry)
        let itemStarts = ListItemStarts.collect(from: sourceBlocks)
        let blocks = DocumentAST.parse(text, scopedRanges: scopedRanges, precomputedBlocks: sourceBlocks,
                                       registry: configuration.extensionRegistry)
        let ctx = Ctx(
            ns: ns,
            fontName: fontName,
            baseFont: baseFont,
            baseLineHeight: baseLineHeight,
            baseParagraphSpacing: baseParagraphSpacing,
            codeFont: codeFont,
            codeBackground: configuration.services.syntaxHighlighter.backgroundColor(),
            codeParagraphStyle: codePara,
            inlineMarkerFont: NSFont.named(fontName, size: hiddenSize) ?? .systemFont(ofSize: hiddenSize),
            caret: caretLocation,
            selection: selection,
            config: configuration,
            extensionsByID: configuration.extensionsByID,
            wikiLinkID: wikiLinkIDProvider,
            scopedRanges: scopedRanges,
            orderedDisplayNumbers: computeOrderedDisplayNumbers(blocks: blocks, ns: ns, itemStarts: itemStarts),
            listDepths: ListGeometry.depths(blocks: blocks, ns: ns, itemStarts: itemStarts),
            itemStarts: itemStarts,
            sourceBlocks: sourceBlocks
        )
        var attrs: [StyledRange] = []
        for block in blocks where ctx.inScope(block.range) {
            styleBlock(block, font: baseFont, ctx: ctx, into: &attrs)
        }
        shrinkInactiveMarkers(in: blocks, ctx: ctx, into: &attrs)

        // Text/regex passes (AST-agnostic); AST code ranges drive the "skip inside code" checks.
        let codeRanges = collectCodeRanges(in: blocks, ctx: ctx)
        let checkboxRanges = collectCheckboxRanges(in: blocks)
        let linkRanges = collectLinkRanges(in: blocks)
        styleAutoLinks(ctx: ctx, codeRanges: codeRanges, linkRanges: linkRanges, into: &attrs)
        if ctx.config.link.colorsIncompleteLink { styleIncompleteLinkBrackets(ctx: ctx, codeRanges: codeRanges, checkboxRanges: checkboxRanges, into: &attrs) }
        return attrs
    }

    // MARK: - Text/regex-based passes (ported 1:1, AST-agnostic)

    private static func collectCodeRanges(in blocks: [BlockNode], ctx: Ctx) -> [NSRange] {
        var ranges: [NSRange] = []
        func walk(_ nodes: [InlineNode]) {
            for node in nodes {
                switch node {
                case .code(let range, _): ranges.append(range)
                case .emphasis(_, _, _, let children),
                     .link(_, _, _, _, let children, _): walk(children)
                case .ext(let node): walk(node.children)
                default: break
                }
            }
        }
        for block in blocks {
            switch block {
            case .codeBlock(let range), .listCodeBlock(let range), .htmlBlock(let range): ranges.append(range)
            case .frontMatter(let block): ranges.append(block.range)
            case .paragraph(_, let inlines), .heading(_, _, _, let inlines):
                walk(inlines)
            case .blockquote(let range, let inlines):
                walk(inlines)
                for role in QuoteLineRoles.roles(for: range, in: ctx.sourceBlocks) where role.isHTML {
                    ranges.append(ctx.ns.lineRange(for: NSRange(location: role.location, length: 0)))
                }
            case .list(_, let items):
                for item in items {
                    walk(item.inlines)
                    if let htmlStart = item.htmlStart {
                        ranges.append(NSRange(location: htmlStart, length: max(0, NSMaxRange(item.contentRange) - htmlStart)))
                    }
                }
            case .ext(let node):
                walk(node.inlines)
            default: break
            }
        }
        return ranges
    }

    private static func isInCode(_ range: NSRange, _ codeRanges: [NSRange]) -> Bool {
        codeRanges.contains { NSIntersectionRange($0, range).length > 0 }
    }

    /// Full ranges of markdown links `[text](url)` and wiki links `[[…]]`. The NSDataDetector
    /// auto-link pass skips URLs inside these, so a link's own `(url)` isn't independently
    /// linkified into a second, competing `.link` region overlapping the link (which offsets
    /// the click edit-zone and makes the raw URL navigable).
    private static func collectLinkRanges(in blocks: [BlockNode]) -> [NSRange] {
        var ranges: [NSRange] = []
        func walk(_ nodes: [InlineNode]) {
            for node in nodes {
                switch node {
                case .link(let range, _, _, _, let children, _):
                    ranges.append(range)
                    walk(children)
                case .wikiLink(let range, _, _, _):
                    ranges.append(range)
                case .emphasis(_, _, _, let children):
                    walk(children)
                case .ext(let node):
                    walk(node.children)
                default: break
                }
            }
        }
        for block in blocks {
            switch block {
            case .paragraph(_, let inlines), .heading(_, _, _, let inlines), .blockquote(_, let inlines):
                walk(inlines)
            case .list(_, let items):
                for item in items { walk(item.inlines) }
            case .ext(let node):
                walk(node.inlines)
            default: break
            }
        }
        return ranges
    }

    /// Checkbox boxes (`[ ]`/`[x]`), excluded so the incomplete-link pass doesn't repaint their brackets.
    private static func collectCheckboxRanges(in blocks: [BlockNode]) -> [NSRange] {
        var ranges: [NSRange] = []
        for block in blocks {
            if case .list(_, let items) = block {
                for item in items where item.checkbox != nil { ranges.append(item.checkbox!) }
            }
        }
        return ranges
    }

    private static func regex(_ pattern: String, _ anchored: Bool = true) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: anchored ? [.anchorsMatchLines] : [])
    }

    private static let incompleteLinkPatterns: [NSRegularExpression] =
        [#"\[\]"#, #"\[\[\]\]"#, #"\[[^\]\r\n]*$"#, #"\[[^\]\r\n]+\](?!\()"#,
         #"\[[^\]\r\n]+\]\([^)\r\n]*$"#, #"\[[^\]\r\n]+\]\(\)"#].compactMap { regex($0, false) }

    /// Tag a thematic-break line for a full-width rule (AST-driven); suppressed while the caret edits it.
    ///
    /// When `configuration.thematicBreak` maps this line's marker to a mark,
    /// `.thematicBreakMark` rides along and the fragment draws that string
    /// centered instead of the rule. Resolving here rather than at draw time
    /// keeps the presentation decision next to the configuration (`Ctx` already
    /// carries it) and leaves the fragment with nothing to look up.
    private static func styleThematicBreak(range: NSRange, ctx: Ctx, into attrs: inout [StyledRange]) {
        var hr = range
        while hr.length > 0 {
            let last = ctx.ns.character(at: NSMaxRange(hr) - 1)
            guard last == 0x0A || last == 0x0D else { break }
            hr.length -= 1
        }
        guard hr.length > 0,
              !(NSLocationInRange(ctx.caret, hr) || ctx.caret == NSMaxRange(hr)) else { return }
        var tags: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.clear,
            .thematicBreak: true,
        ]
        let mark = ctx.config.thematicBreak.mark(forMarker: thematicBreakMarker(in: hr, ctx: ctx))
        if let mark {
            tags[.thematicBreakMark] = mark.text
            tags[.thematicBreakMarkScale] = mark.scale
        }
        attrs.append((hr, tags))

        // A mark bigger than body size needs the line to grow with it, or it
        // would be drawn over the paragraphs above and below (the fragment
        // paints outside the line box; it does not reserve space).
        let para = NSMutableParagraphStyle()
        if let mark, mark.scale > 1 {
            let height = ceil(ctx.baseLineHeight * mark.scale)
            para.minimumLineHeight = height
            para.maximumLineHeight = height
        }
        attrs.append((hr, [.paragraphStyle: para]))
    }

    /// The marker character of a thematic-break line: its first non-whitespace
    /// character. Sound by construction — `BlockParser.isThematicBreak` accepts
    /// the line only when every non-whitespace character is the same one of
    /// `-`/`*`/`_`. Only trailing newlines are trimmed from the block range, so
    /// leading indent has to be skipped here.
    private static func thematicBreakMarker(in hr: NSRange, ctx: Ctx) -> unichar {
        for offset in 0..<hr.length {
            let c = ctx.ns.character(at: hr.location + offset)
            if c != 0x20 && c != 0x09 { return c }
        }
        return 0
    }

    /// Ordered-list display numbers computed across the WHOLE document, keyed by
    /// each ordered item's marker location. Positional, not the literal digit, so
    /// any edit renumbers correctly; the count carries across a blank line (a
    /// loose-list separator) so `1.`/`2.`⏎blank⏎`2.` shows 1,2,3 — real content
    /// between lists resets it. First item of a run keeps its own start value.
    /// Like MarkdownLists.listRegex but also accepts `)` ordered markers (`5)`),
    /// matching the AST — used by the backward seed scan (group 2 = digits).
    private static let seedOrderedLineRegex = try! NSRegularExpression(
        pattern: #"^\s*((?:(\d+)[.)]|[-•*+])(?:\s+\[[ xX]\])?\s+)"#
    )

    /// First non-blank character in a range answers "was there content in the
    /// hole between two scoped blocks" without materializing the substring.
    private static let nonWhitespace = CharacterSet.whitespacesAndNewlines.inverted

    /// Replays the ordered-list run that continues ABOVE `loc` (scanning backward
    /// in the full source: same-indent items counted, blank lines skipped, real
    /// content stops it) and returns the next number per indent. Lets a scoped
    /// restyle that only sees a local window continue the document's numbering.
    private static func seedOrderedCounters(above loc: Int, in ns: NSString, itemStarts: ListItemStarts?) -> [Int: Int] {
        guard loc > 0, loc <= ns.length else { return [:] }
        var runLines: [(indent: Int, number: Int?)] = []   // bottom-to-top; nil = bullet/other list
        // From the START of loc's line: callers pass a MARKER offset, which for
        // an indented item still sits inside its own line — scanning up from
        // there counted the item itself, so every nested list rendered one too
        // high ("  1. a" showing 2.).
        var scan = ns.lineRange(for: NSRange(location: min(loc, ns.length), length: 0)).location
        while scan > 0 {
            let lineRange = ns.lineRange(for: NSRange(location: scan - 1, length: 0))
            let shape = seedLineShape(lineRange, in: ns)
            if shape == .unindentedProse { break }
            if shape != .other {
                scan = lineRange.location
                continue
            }
            let line = ns.substring(with: lineRange) as NSString
            let full = NSRange(location: 0, length: line.length)
            if (line as String).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                scan = lineRange.location                    // blank line: loose-list spacing
                continue
            }
            if let itemStarts, !itemStarts.startsItem(lineRange) {
                let text = line as String
                let indented = text.first == " " || text.first == "\t"
                guard BlockParser.isListContinuation(text) || (indented && BlockParser.isListItem(text)) else { break }
                scan = lineRange.location
                continue
            }
            guard let m = seedOrderedLineRegex.firstMatch(in: line as String, range: full) else {
                guard BlockParser.isListContinuation(line as String) else { break }
                scan = lineRange.location
                continue
            }
            let ws = MarkdownLists.leadingWhitespaceRegex.firstMatch(in: line as String, range: full)
                .map { line.substring(with: $0.range) } ?? ""
            let number = m.range(at: 2).location != NSNotFound ? Int(line.substring(with: m.range(at: 2))) : nil
            // Key by the raw leading-whitespace char count to match the parser's
            // `item.indent` used by computeOrderedDisplayNumbers — otherwise a
            // nested item's seed counter wouldn't line up and it'd fall back to
            // the literal digit.
            runLines.append(((ws as NSString).length, number))
            scan = lineRange.location
        }
        var counters: [Int: Int] = [:]
        for item in runLines.reversed() {                    // replay top-to-bottom
            if let number = item.number {
                counters[item.indent] = (counters[item.indent] ?? number) + 1
            } else {
                counters[item.indent] = nil
            }
            for key in counters.keys where key > item.indent { counters[key] = nil }
        }
        return counters
    }

    private enum SeedLineShape { case blank, indentedProse, unindentedProse, other }

    private static let seedMarkerCharacters = Set("-*+#>_|$".utf16)

    private static func isSeedWhitespace(_ character: unichar) -> Bool {
        if character < 0x80 { return character == 0x20 || (0x09 ... 0x0D).contains(character) }
        guard let scalar = Unicode.Scalar(character) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    private static func seedLineShape(_ lineRange: NSRange, in ns: NSString) -> SeedLineShape {
        let end = NSMaxRange(lineRange)
        var index = lineRange.location
        var onlySpacesAndTabs = true
        while index < end {
            let character = ns.character(at: index)
            if character == 0x20 || character == 0x09 {
                index += 1
            } else if isSeedWhitespace(character) {
                onlySpacesAndTabs = false
                index += 1
            } else {
                break
            }
        }
        guard index < end else { return .blank }
        let first = ns.character(at: index)
        guard onlySpacesAndTabs, first > 0x20, first < 0x7F, !(0x30 ... 0x39).contains(first),
              !seedMarkerCharacters.contains(first) else { return .other }
        return index > lineRange.location ? .indentedProse : .unindentedProse
    }

    private static func computeOrderedDisplayNumbers(blocks: [BlockNode], ns: NSString, itemStarts: ListItemStarts?) -> [Int: Int] {
        var result: [Int: Int] = [:]
        var counters: [Int: Int] = [:]
        // `blocks` is NOT the document: a scoped restyle keeps only the blocks that
        // intersect the scope, and a multi-region scope (caret paragraph + previous
        // caret paragraph, built on every click) drops everything between them —
        // including the prose whose `default:` below is what ends a run. So treat
        // every discontinuity like a fresh start and re-seed from the SOURCE, the
        // only thing that can still see the skipped text. Lazily, at the first
        // ordered item after the gap, so prose/bullet restyles never pay the scan.
        var needsSeed = true
        var contiguousEnd: Int?
        for block in blocks {
            if let contiguousEnd, block.range.location > contiguousEnd,
               ns.rangeOfCharacter(from: Self.nonWhitespace, options: [],
                                   range: NSRange(location: contiguousEnd,
                                                  length: block.range.location - contiguousEnd)).location != NSNotFound {
                // Only CONTENT in the hole ends the run. A hole of pure blank
                // lines is loose-list spacing — and it is the shape the
                // coordinator's forward walk hands us (list, list, list, blanks
                // skipped), where re-seeding meant one full backward scan per
                // item: 639 ms for a single Return in an 800-item loose list.
                counters = [:]
                needsSeed = true
            }
            contiguousEnd = NSMaxRange(block.range)
            switch block {
            case .list(let listRange, let items):
                // A scoped node carries only the items the scope reached, so the
                // hole check has to bound BOTH ends of the item run against the
                // block, not just the space between two materialized items: seeded
                // with the block's start here, closed against its end below.
                var previousItemEnd: Int? = listRange.location
                for item in items {
                    if let previousItemEnd,
                       item.range.location > previousItemEnd {
                        counters = [:]
                        needsSeed = true
                    }
                    if item.isContinuation {
                        previousItemEnd = NSMaxRange(item.range)
                        continue
                    }
                    if item.ordered, let literal = item.number {
                        if needsSeed {
                            counters = seedOrderedCounters(above: item.marker.location, in: ns, itemStarts: itemStarts)
                            needsSeed = false
                        }
                        let n = counters[item.indent] ?? literal
                        result[item.marker.location] = n
                        counters[item.indent] = n + 1
                    } else {
                        counters[item.indent] = nil
                    }
                    for key in counters.keys where key > item.indent { counters[key] = nil }
                    previousItemEnd = NSMaxRange(item.range)
                }
                // Items the scope dropped from the TAIL are not "already counted".
                // Leaving contiguousEnd at the block's end hides them, so the next
                // block sees only the blank separator, reads it as loose-list
                // spacing, and carries a short count into a fresh run. Ending the
                // stretch at the last materialized item turns them back into the
                // content hole they are.
                if let previousItemEnd, previousItemEnd < NSMaxRange(listRange) {
                    contiguousEnd = previousItemEnd
                }
            case .blank, .listCodeBlock:
                break                     // blank lines keep the count (spacing, not a reset)
            case .paragraph(_, let inlines) where inlines.isEmpty:
                break                     // an empty paragraph line is spacing too
            default:
                counters = [:]            // real text/content ends the run
                needsSeed = false         // a seed scan would stop on this line anyway
            }
        }
        return result
    }

    /// AST list-item decoration: indent paragraph, `•` bullet, checkbox + strikethrough, all caret-aware.
    @discardableResult
    private static func styleListItem(_ item: ListItem, displayNumber: Int?, paragraphSpacing: CGFloat, ctx: Ctx, into attrs: inout [StyledRange]) -> CGFloat? {
        if let owner = item.continuationOf {
            styleListContinuation(item, owner: owner, paragraphSpacing: paragraphSpacing, ctx: ctx, into: &attrs)
            return nil
        }
        // `helpersEnabled` switches EDITING conveniences (auto-continue,
        // auto-indent, `- ` → `•`) — its own doc promises lists still render.
        // Returning here for every item also dropped the `.taskCheckbox`
        // attribute, and drawing, the hit test and the toggle all read that
        // one attribute, so switching the helpers off removed task lists from
        // the app altogether (#1031). A task item keeps its box; the bullet
        // and number overlays stay with the helpers.
        let helpers = ctx.config.lists.helpersEnabled
        guard helpers || item.checkbox != nil else { return nil }

        // Line content (item line minus its trailing newline).
        var line = item.range
        while line.length > 0 {
            let last = ctx.ns.character(at: NSMaxRange(line) - 1)
            guard last == 0x0A || last == 0x0D else { break }
            line.length -= 1
        }

        // 1. Indent paragraph style (hanging indent so wrapped lines align).
        let wsRange = NSRange(location: item.range.location, length: item.marker.location - item.range.location)
        // Revealed while the caret edits the syntax (same test as the early
        // return below): the raw `- [ ]` stays at full advance.
        let taskRevealed: Bool = {
            guard let box = item.checkbox else { return false }
            let syntax = NSRange(location: item.marker.location, length: NSMaxRange(box) - item.marker.location)
            // Caret edit OR a selection sweeping the syntax reveals the raw
            // `- [ ]` — matching how token-based elements reveal on selection.
            return NSLocationInRange(ctx.caret, syntax) || ctx.caret == NSMaxRange(box)
                || ctx.selectionIntersects(syntax)
        }()
        // Hidden task item shares the bullet geometry: `[ ] ` collapses to ~zero
        // advance below, so the hanging indent measures only `- ` and task
        // content aligns with bullet content (the box replaces the bullet slot).
        let markerGroup: NSRange
        if let box = item.checkbox, !taskRevealed {
            markerGroup = NSRange(location: item.marker.location,
                                  length: box.location - item.marker.location)
        } else {
            markerGroup = NSRange(location: item.marker.location,
                                  length: item.contentRange.location - item.marker.location)
        }
        // An ordered item whose displayed number differs from its source digit
        // gets its WHOLE marker overlaid (below); the hanging indent must then
        // measure the DISPLAY marker so wrapped lines align at any digit count.
        // Off for tasks (the checkbox branch owns those).
        //
        // Neither the caret nor a selection takes the overlay down. Every other
        // markdown construct reveals its source under one, but an ordered
        // marker's source digit is the one thing the reader never authored: it
        // is positional, and a run written `1./1./1.` would flip a number back
        // to `1.` on a plain click or a ⌘A. The digits stay hidden and the
        // painter keeps drawing the display number under the selection
        // highlight, which is sized to the same kerned slot.
        let orderedOverlayActive = item.ordered && item.checkbox == nil && item.number != nil
            && displayNumber != nil && displayNumber != item.number
        // Keep the source punctuation (`.` or `)`) when overlaying, so a paren list stays a paren list.
        let orderedPunct = orderedOverlayActive && item.marker.length > 0
            ? ctx.ns.substring(with: NSRange(location: NSMaxRange(item.marker) - 1, length: 1)) : "."
        // Via the memoized measure — list markers are a tiny repeated set (`- `, `1. `).
        let markerWidth: CGFloat = {
            if orderedOverlayActive, let displayNumber {
                let gap = ctx.ns.substring(with: NSRange(location: NSMaxRange(item.marker),
                                                         length: item.contentRange.location - NSMaxRange(item.marker)))
                return HeadingHelpers.textWidth("\(displayNumber)\(orderedPunct)" + gap, font: ctx.baseFont)
            }
            return HeadingHelpers.textWidth(ctx.ns.substring(with: markerGroup), font: ctx.baseFont)
        }()
        let ps = NSMutableParagraphStyle()
        guard helpers else {
            // Helpers off means NO list indent — but the box is drawn to the
            // LEFT of the content (`boxX = contentX - size - gap`), so a task
            // line gets exactly that much room and not a point more. Without
            // it the box lands at x ≈ -9, off the edge (measured).
            //
            // Everything else here mirrors the BASE paragraph style
            // (`TextStylingService.makeBaseFontAndStyle`) rather than being
            // left at its defaults. A paragraph style replaces the base one
            // wholesale, so an unpinned line height let the line fall back to
            // the font's natural height: the content height flipped 26 ↔ 24
            // as the line crossed in and out of being a task item, and the
            // text below jumped by those 2pt on the way.
            let room = max(0, TaskCheckboxGeometry.size(for: ctx.baseFont)
                              + TaskCheckboxGeometry.gap - markerWidth)
            ps.minimumLineHeight = ctx.baseLineHeight + ctx.config.paragraph.lineHeightExtraSpacing
            ps.lineSpacing = 0
            ps.paragraphSpacing = paragraphSpacing
            ps.paragraphSpacingBefore = 0
            ps.lineBreakMode = .byWordWrapping
            ps.tabStops = (1...24).map {
                NSTextTab(textAlignment: .left, location: CGFloat($0) * ctx.config.lists.indentPerLevel)
            }
            ps.defaultTabInterval = 0
            ps.firstLineHeadIndent = room
            ps.headIndent = room + markerWidth
            attrs.append((line, [.paragraphStyle: ps]))
            if let box = item.checkbox, !taskRevealed {
                styleTaskMarker(item, box: box, ctx: ctx, into: &attrs)
            }
            return ps.headIndent
        }
        let lineHeight = ctx.baseLineHeight + ctx.config.lists.extraLineHeight
        ps.minimumLineHeight = lineHeight
        ps.maximumLineHeight = lineHeight
        ps.lineSpacing = 0
        ps.paragraphSpacing = paragraphSpacing
        ps.paragraphSpacingBefore = 0
        ps.defaultTabInterval = ctx.config.lists.indentPerLevel
        let depth = ctx.listDepths[item.marker.location]
            ?? ListGeometry.depth(ofItemLineAt: item.range.location, in: ctx.ns, itemStarts: ctx.itemStarts)
        let markerGap = applyListLineIndent(ps, whitespace: wsRange, markerWidth: markerWidth,
                                            rightAligned: item.ordered && item.checkbox == nil, depth: depth, base: 0, ctx: ctx)
        if item.marker.length > 0 { attrs.append((item.marker, [.listDepth: depth])) }
        attrs.append((line, [.paragraphStyle: ps]))
        if markerGap > 0, !item.ordered, item.marker.length > 0 {
            attrs.append((NSRange(location: NSMaxRange(item.marker) - 1, length: 1), [.kern: markerGap]))
        }

        // 2. Marker decoration (suppressed while the caret edits the syntax).
        if let box = item.checkbox {
            if taskRevealed { return ps.headIndent }
            styleTaskMarker(item, box: box, ctx: ctx, into: &attrs)
        } else if !item.ordered {
            let syntax = NSRange(location: item.marker.location,
                                 length: item.contentRange.location - item.marker.location)
            if NSLocationInRange(ctx.caret, syntax) { return ps.headIndent }
            attrs.append((item.marker, [.bulletMarker: true, .foregroundColor: NSColor.clear]))
        } else if orderedOverlayActive, let displayNumber {
            // Hide the ENTIRE source marker (digits + dot) as one unit and paint
            // the whole display marker "N." over it, so the dot travels with the
            // digits.
            //
            // Hidden by SIZE, like every other marker this engine hides, not by a
            // clear colour: NSTextView.selectedTextAttributes carries a
            // `selectedTextColor`, so it repaints every selected glyph opaque —
            // a colour-hidden marker comes back under the highlight and collides
            // with the number painted over it. A shrunken run cannot be
            // repainted into visibility. The colour stays as a second line of
            // defence against sub-pixel residue at extreme zoom.
            //
            // Kern that near-zero run back out to the display marker's width so
            // the slot, the hanging indent and the selection highlight all
            // measure the same thing. Horizontal only — a scaled-UP font would
            // inflate the marker ascent and push the content baseline down under
            // the pinned line height.
            let hiddenW = (ctx.ns.substring(with: item.marker) as NSString)
                .size(withAttributes: [.font: ctx.inlineMarkerFont]).width
            let displayW = ("\(displayNumber)\(orderedPunct)" as NSString)
                .size(withAttributes: [.font: ctx.baseFont]).width
            var markerAttrs: [NSAttributedString.Key: Any] = [
                .orderedMarker: "\(displayNumber)\(orderedPunct)",
                .foregroundColor: NSColor.clear,
                .font: ctx.inlineMarkerFont,
            ]
            if abs(displayW - hiddenW) > 0.01 {
                markerAttrs[.kern] = (displayW - hiddenW) / CGFloat(max(1, item.marker.length))
            }
            attrs.append((item.marker, markerAttrs))
        }
        return ps.headIndent
    }

    private static func styleListContinuation(_ item: ListItem, owner: NSRange, paragraphSpacing: CGFloat, ctx: Ctx, into attrs: inout [StyledRange]) {
        guard ctx.config.lists.helpersEnabled else { return }
        let ownerItem = DocumentAST.listItemHeader(owner, ctx.ns)
        var scratch: [StyledRange] = []
        guard let contentIndent = styleListItem(ownerItem, displayNumber: ctx.orderedDisplayNumbers[ownerItem.marker.location],
                                                paragraphSpacing: paragraphSpacing, ctx: ctx, into: &scratch) else { return }
        var line = item.range
        while line.length > 0 {
            let last = ctx.ns.character(at: NSMaxRange(line) - 1)
            guard last == 0x0A || last == 0x0D else { break }
            line.length -= 1
        }
        let leading = ctx.ns.substring(with: NSRange(location: item.range.location, length: item.indent))
        let lineHeight = ctx.baseLineHeight + ctx.config.lists.extraLineHeight
        let ps = NSMutableParagraphStyle()
        ps.minimumLineHeight = lineHeight
        ps.maximumLineHeight = lineHeight
        ps.lineSpacing = 0
        ps.paragraphSpacing = paragraphSpacing
        ps.paragraphSpacingBefore = 0
        ps.defaultTabInterval = ctx.config.lists.indentPerLevel
        if leading.contains("\t") {
            ps.tabStops = [NSTextTab(textAlignment: .left, location: contentIndent)]
            ps.firstLineHeadIndent = 0
            ps.headIndent = contentIndent
        } else {
            let leadingWidth = HeadingHelpers.textWidth(leading, font: ctx.baseFont)
            ps.tabStops = []
            ps.firstLineHeadIndent = max(0, contentIndent - leadingWidth)
            ps.headIndent = ps.firstLineHeadIndent + leadingWidth
        }
        attrs.append((line, [.paragraphStyle: ps]))
    }

    /// A task item's own decoration, shared by both geometries: hide `- [ ] `,
    /// hang the drawn box on the `[ ]` range, strike a checked item through.
    private static func styleTaskMarker(_ item: ListItem, box: NSRange, ctx: Ctx,
                                        into attrs: inout [StyledRange]) {
        let spacer = NSRange(location: NSMaxRange(item.marker), length: box.location - NSMaxRange(item.marker))
        // `- ` keeps full advance (the box's slot, like the bullet `•`);
        // `[ ]` + trailing space collapse to the hidden-marker font so the
        // content starts at the bullet-content x.
        attrs.append((item.marker, [.foregroundColor: NSColor.clear]))
        if spacer.length > 0 { attrs.append((spacer, [.foregroundColor: NSColor.clear])) }
        attrs.append((box, [.taskCheckbox: item.checked, .foregroundColor: NSColor.clear,
                            .font: ctx.inlineMarkerFont]))
        let postGap = NSRange(location: NSMaxRange(box),
                              length: item.contentRange.location - NSMaxRange(box))
        if postGap.length > 0 {
            attrs.append((postGap, [.foregroundColor: NSColor.clear, .font: ctx.inlineMarkerFont]))
        }
        if item.checked, NSMaxRange(item.range) > NSMaxRange(box) {
            attrs.append((NSRange(location: NSMaxRange(box), length: NSMaxRange(item.range) - NSMaxRange(box)), [
                .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                .strikethroughColor: ctx.theme.strikethroughColor,
            ]))
        }
    }

    private static func styleAutoLinks(ctx: Ctx, codeRanges: [NSRange], linkRanges: [NSRange], into attrs: inout [StyledRange]) {
        let types = ctx.config.link.detectedLinkTypes
        guard !types.isEmpty else { return }
        for scan in ctx.scanRanges {
            for (range, url) in autoLinkMatches(in: ctx, scan: scan, types: types)
            where !isInCode(range, codeRanges) && !isInCode(range, linkRanges) {
                attrs.append((range, [
                    .link: url,
                    .spellingState: 0,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .foregroundColor: ctx.theme.link,
                ]))
            }
        }
    }

    private static let autoLinkDetectorLock = NSLock()
    private static var autoLinkDetectors: [DetectedLinkTypes: NSDataDetector] = [:]

    static func autoLinkDetector(for types: DetectedLinkTypes) -> NSDataDetector? {
        let checkingTypes = types.checkingTypes
        guard !checkingTypes.isEmpty else { return nil }
        return autoLinkDetectorLock.withLock {
            if let detector = autoLinkDetectors[types] { return detector }
            let detector = try? NSDataDetector(types: checkingTypes.rawValue)
            autoLinkDetectors[types] = detector
            return detector
        }
    }

    static func detectedLinkURL(for match: NSTextCheckingResult, in text: NSString) -> URL? {
        switch match.resultType {
        case .link:
            return match.url
        case .phoneNumber:
            return match.phoneNumber.flatMap(telephoneURL(forPhoneNumber:))
        case .address:
            return mapsURL(forPostalAddress: text.substring(with: match.range))
        default:
            return nil
        }
    }

    static func telephoneURL(forPhoneNumber phoneNumber: String) -> URL? {
        let dialable = String(phoneNumber.filter { $0.isASCII && ($0.isNumber || "+*#,;".contains($0)) })
        guard dialable.contains(where: \.isNumber) else { return nil }
        return URL(string: "tel:\(dialable)")
    }

    static func mapsURL(forPostalAddress address: String) -> URL? {
        let query = address.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !query.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "maps"
        components.host = ""
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        return components.url
    }

    static func flightStatusURL(airlineCode: String, flightNumber: Int) -> URL? {
        let airline = airlineCode.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.uppercased()
        guard !airline.isEmpty, flightNumber > 0 else { return nil }
        return URL(string: "https://www.flightaware.com/live/flight/\(airline)\(flightNumber)")
    }

    private final class AutoLinkMatches {
        let matches: [(range: NSRange, url: URL)]
        init(_ matches: [(range: NSRange, url: URL)]) { self.matches = matches }
    }

    private static let autoLinkCache: NSCache<NSString, AutoLinkMatches> = {
        let cache = NSCache<NSString, AutoLinkMatches>()
        cache.countLimit = 4096
        return cache
    }()

    static let autoLinkCacheMaximumScanLength = 16_384

    private static let autoLinkPreparationQueue = DispatchQueue(label: "MarkdownASTStyler.autoLinkPreparation", qos: .utility)

    private final class AutoLinkPreparation {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    private static var autoLinkPreparation: AutoLinkPreparation?

    static func detectAutoLinks(in text: String, range: NSRange, types: DetectedLinkTypes) -> [(range: NSRange, url: URL)] {
        let ns = text as NSString
        guard let detector = autoLinkDetector(for: types) else { return [] }
        var found: [(range: NSRange, url: URL)] = []
        detector.enumerateMatches(in: text, range: range) { match, _, _ in
            guard let match, let url = detectedLinkURL(for: match, in: ns) else { return }
            found.append((match.range, url))
        }
        return found
    }

    static let autoLinkMatchesDidRefine = Notification.Name("MarkdownEngine.autoLinkMatchesDidRefine")
    static let refinedParagraphUserInfoKey = "paragraph"

    static func ranges(ofParagraph paragraph: String, in text: NSString) -> [NSRange] {
        guard !paragraph.isEmpty else { return [] }
        var found: [NSRange] = []
        var searchRange = NSRange(location: 0, length: text.length)
        while searchRange.length > 0 {
            let match = text.range(of: paragraph, options: .literal, range: searchRange)
            guard match.location != NSNotFound else { break }
            found.append(match)
            searchRange = NSRange(location: NSMaxRange(match), length: text.length - NSMaxRange(match))
        }
        return found
    }

    private static let refinedAutoLinkCache: NSCache<NSString, AutoLinkMatches> = {
        let cache = NSCache<NSString, AutoLinkMatches>()
        cache.countLimit = 4096
        return cache
    }()

    private struct AutoLinkRefinementRequest: Sendable {
        let paragraph: String
        let types: DetectedLinkTypes
    }

    private static let autoLinkRefinementLock = NSLock()
    private static var autoLinkRefinementsPending: Set<String> = []

    private static let autoLinkRefinementRequests: AsyncStream<AutoLinkRefinementRequest>.Continuation = {
        let (stream, continuation) = AsyncStream.makeStream(of: AutoLinkRefinementRequest.self)
        Task.detached(priority: .utility) {
            for await request in stream {
                await refineAutoLinkMatches(forParagraphText: request.paragraph, types: request.types)
            }
        }
        return continuation
    }()

    private static func autoLinkCacheKey(_ paragraph: String, _ types: DetectedLinkTypes) -> NSString {
        "\(types.rawValue)|\(paragraph)" as NSString
    }

    private static func providesRefinedAutoLinks(_ types: DetectedLinkTypes) -> Bool {
        #if canImport(DataDetection)
        if #available(macOS 26.0, iOS 26.0, *) {
            return !types.intersection([.flightNumbers, .shipmentTrackingNumbers]).isEmpty
        }
        #endif
        return false
    }

    private static func provisionalAutoLinkMatches(forParagraphText paragraph: String, types: DetectedLinkTypes) -> [(range: NSRange, url: URL)] {
        let key = autoLinkCacheKey(paragraph, types)
        if let cached = autoLinkCache.object(forKey: key) { return cached.matches }
        let matches = detectAutoLinks(in: paragraph, range: NSRange(location: 0, length: (paragraph as NSString).length), types: types)
        autoLinkCache.setObject(AutoLinkMatches(matches), forKey: key)
        return matches
    }

    private static func cachedAutoLinkMatches(forParagraphText paragraph: NSString, types: DetectedLinkTypes) -> [(range: NSRange, url: URL)] {
        let text = paragraph as String
        let key = autoLinkCacheKey(text, types)
        if let refined = refinedAutoLinkCache.object(forKey: key) { return refined.matches }
        let matches = provisionalAutoLinkMatches(forParagraphText: text, types: types)
        if providesRefinedAutoLinks(types) {
            let isNew = autoLinkRefinementLock.withLock { autoLinkRefinementsPending.insert(key as String).inserted }
            if isNew { autoLinkRefinementRequests.yield(AutoLinkRefinementRequest(paragraph: text, types: types)) }
        }
        return matches
    }

    @discardableResult
    static func refineAutoLinkMatches(forParagraphText paragraph: String, types: DetectedLinkTypes) async -> [(range: NSRange, url: URL)] {
        let key = autoLinkCacheKey(paragraph, types)
        defer { _ = autoLinkRefinementLock.withLock { autoLinkRefinementsPending.remove(key as String) } }
        if let refined = refinedAutoLinkCache.object(forKey: key) { return refined.matches }
        let provisional = provisionalAutoLinkMatches(forParagraphText: paragraph, types: types)
        guard providesRefinedAutoLinks(types) else { return provisional }
        var added: [(range: NSRange, url: URL)] = []
        #if canImport(DataDetection)
        if #available(macOS 26.0, iOS 26.0, *) {
            added = await SystemDataDetection.matches(in: paragraph, types: types).filter { candidate in
                !provisional.contains { NSIntersectionRange($0.range, candidate.range).length > 0 }
            }
        }
        #endif
        let refined = (provisional + added).sorted { $0.range.location < $1.range.location }
        refinedAutoLinkCache.setObject(AutoLinkMatches(refined), forKey: key)
        if !added.isEmpty {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: autoLinkMatchesDidRefine, object: nil, userInfo: [refinedParagraphUserInfoKey: paragraph])
            }
        }
        return refined
    }

    static func prepareAutoLinkMatches(in text: String, types: DetectedLinkTypes) {
        guard !types.isEmpty else { return }
        autoLinkPreparation?.cancel()
        let document = NSString(string: text)
        let preparation = AutoLinkPreparation()
        autoLinkPreparation = preparation
        autoLinkPreparationQueue.async {
            var location = 0
            while location < document.length, !preparation.isCancelled {
                let paragraph = document.paragraphRange(for: NSRange(location: location, length: 0))
                if paragraph.length <= autoLinkCacheMaximumScanLength {
                    _ = cachedAutoLinkMatches(forParagraphText: document.substring(with: paragraph) as NSString, types: types)
                }
                location = NSMaxRange(paragraph)
            }
        }
    }

    private static func autoLinkMatches(in ctx: Ctx, scan: NSRange, types: DetectedLinkTypes) -> [(range: NSRange, url: URL)] {
        guard scan.length > 0, scan.length <= autoLinkCacheMaximumScanLength else {
            return detectAutoLinks(in: ctx.text, range: scan, types: types)
        }
        let paragraph = ctx.ns.substring(with: scan) as NSString
        let relative = cachedAutoLinkMatches(forParagraphText: paragraph, types: types)
        return relative.map { (NSRange(location: $0.range.location + scan.location, length: $0.range.length), $0.url) }
    }

    private static func styleIncompleteLinkBrackets(ctx: Ctx, codeRanges: [NSRange], checkboxRanges: [NSRange], into attrs: inout [StyledRange]) {
        // Every pattern starts with `\[`, so no `[` in the text ⇒ no match: skip
        // all 6 regex sweeps (the 78ms on hits=0 docs).
        guard ctx.scanRanges.contains(where: { ctx.ns.range(of: "[", options: [], range: $0).location != NSNotFound }) else { return }
        let muted = ctx.theme.mutedText
        let faded = ctx.theme.incompleteLink.withAlphaComponent(ctx.config.link.incompleteLinkAlpha)
        for re in incompleteLinkPatterns {
            for scan in ctx.scanRanges {
              for m in re.matches(in: ctx.text, options: [], range: scan)
                  where !isInCode(m.range, codeRanges) && !isInCode(m.range, checkboxRanges) {
                // One range per RUN of same-colored characters, not per character: a
                // single `[Design System]` used to emit 15 ranges, and the note in the
                // bug report reached 25,504 from this pass alone — every one of them a
                // separate storage mutation downstream.
                var runStart = m.range.location
                var runLength = 0
                var runIsBracket = false
                for ch in ctx.ns.substring(with: m.range) {
                    let isBracket = ch == "[" || ch == "]" || ch == "(" || ch == ")"
                    let width = ch.utf16.count
                    if runLength > 0, isBracket != runIsBracket {
                        attrs.append((NSRange(location: runStart, length: runLength),
                                      [.foregroundColor: runIsBracket ? muted : faded]))
                        runStart += runLength
                        runLength = 0
                    }
                    runIsBracket = isBracket
                    runLength += width
                }
                if runLength > 0 {
                    attrs.append((NSRange(location: runStart, length: runLength),
                                  [.foregroundColor: runIsBracket ? muted : faded]))
                }
              }
            }
        }
    }

    /// Shared inputs threaded through the walk.
    /// Internal (not private) so per-construct styling can live in its own
    /// file — see `MarkdownASTStyler+Directives.swift`.
    struct Ctx {
        let ns: NSString
        let fontName: String
        let baseFont: NSFont
        let baseLineHeight: CGFloat
        let baseParagraphSpacing: CGFloat
        let codeFont: NSFont
        let codeBackground: NSColor
        let codeParagraphStyle: NSParagraphStyle
        let inlineMarkerFont: NSFont
        let caret: Int
        /// The full selected range (nil/empty when the selection is a bare
        /// caret). Token-based elements already reveal on selection via
        /// `activeTokenIndices(selection:)`; this brings the same signal to
        /// non-token elements (task checkboxes). Proven root cause: the
        /// caret-only reveal can hit at most ONE selected task line — every
        /// other selected line stayed hidden.
        let selection: NSRange?
        let config: MarkdownEditorConfiguration
        let extensionsByID: [String: any MarkdownExtension]
        let wikiLinkID: (NSRange) -> String?
        let scopedRanges: [NSRange]?
        let orderedDisplayNumbers: [Int: Int]
        let listDepths: [Int: Int]
        let itemStarts: ListItemStarts?
        let sourceBlocks: [Block]

        /// True when a non-empty selection overlaps `range` — the selection
        /// counterpart of `isActive` for elements that reveal on select.
        func selectionIntersects(_ range: NSRange) -> Bool {
            guard let selection, selection.length > 0 else { return false }
            return NSIntersectionRange(selection, range).length > 0
        }

        /// Active (syntax revealed) when the caret is inside the range or at its end (minus a newline).
        func isActive(_ range: NSRange) -> Bool {
            if NSLocationInRange(caret, range) { return true }
            guard range.length > 0, caret == NSMaxRange(range) else { return false }
            let last = ns.character(at: caret - 1)
            return last != 0x0A && last != 0x0D
        }
        var theme: MarkdownEditorTheme { config.theme }
        var text: String { ns as String }
        var fullRange: NSRange { NSRange(location: 0, length: ns.length) }
        /// Whether a range falls in the styled region (nil scope = whole doc).
        func inScope(_ r: NSRange) -> Bool {
            guard let scopedRanges else { return true }
            return scopedRanges.contains { NSIntersectionRange($0, r).length > 0 }
        }
        /// Ranges the regex/text passes scan (edited paragraphs, or whole doc).
        var scanRanges: [NSRange] { scopedRanges ?? [fullRange] }
    }

    // MARK: - Blocks

    private static func styleBlock(_ block: BlockNode, font: NSFont, ctx: Ctx, into attrs: inout [StyledRange]) {
        switch block {
        case .paragraph(_, let inlines):
            styleInlines(inlines, font: font, ctx: ctx, into: &attrs)

        case .heading(let level, let range, let markers, let inlines):
            let (headingFont, lineHeight) = headingFontAndLineHeight(level: level, ctx: ctx)
            let headingPara = NSMutableParagraphStyle()
            headingPara.minimumLineHeight = lineHeight
            headingPara.maximumLineHeight = lineHeight
            let headingParagraph = ctx.ns.paragraphRange(for: range)
            headingPara.paragraphSpacingBefore = headingParagraph.location == 0 ? 0
                : max(0, ctx.baseFont.pointSize * ctx.config.headings.spacingAboveInBodyEms(for: level) - ctx.baseParagraphSpacing)
            headingPara.paragraphSpacing = ctx.baseFont.pointSize
            attrs.append((headingParagraph, [.paragraphStyle: headingPara]))
            attrs.append((range, [.font: headingFont]))
            for marker in markers {
                attrs.append((marker, [.foregroundColor: ctx.theme.headingMarker]))
            }
            styleInlines(inlines, font: headingFont, ctx: ctx, into: &attrs)

        case .blockquote(let range, let inlines):
            var hiddenQuoteMarkers: [StyledRange] = []
            let roles = QuoteLineRoles.roles(for: range, in: ctx.sourceBlocks)
            let rolesByLine = roles.isEmpty ? [:] : Dictionary(roles.map { ($0.location, $0) }, uniquingKeysWith: { first, _ in first })
            styleBlockquote(range: range, roles: rolesByLine, ctx: ctx, into: &attrs, hiddenMarkers: &hiddenQuoteMarkers)
            if roles.contains(where: \.isHeading) {
                for node in inlines {
                    let lineStart = ctx.ns.lineRange(for: NSRange(location: inlineStart(node), length: 0)).location
                    if let role = rolesByLine[lineStart], role.isHeading {
                        styleInlines([node], font: headingFontAndLineHeight(level: role.headingLevel, ctx: ctx).font, ctx: ctx, into: &attrs)
                    } else {
                        styleInlines([node], font: font, ctx: ctx, into: &attrs)
                    }
                }
            } else {
                styleInlines(inlines, font: font, ctx: ctx, into: &attrs)
            }
            attrs.append(contentsOf: hiddenQuoteMarkers)

        case .list(let listRange, let items):
            let itemSpacing = ctx.baseFont.pointSize * ctx.config.lists.itemSpacingInEms
            for item in items {
                let lineEnd = NSMaxRange(item.range)
                let listEnd = NSMaxRange(listRange)
                let endsList = lineEnd >= listEnd || ctx.ns.rangeOfCharacter(
                    from: CharacterSet.whitespacesAndNewlines.inverted, options: [],
                    range: NSRange(location: lineEnd, length: listEnd - lineEnd)).location == NSNotFound
                styleListItem(item, displayNumber: ctx.orderedDisplayNumbers[item.marker.location],
                              paragraphSpacing: endsList ? ctx.baseParagraphSpacing : itemSpacing,
                              ctx: ctx, into: &attrs)
                styleInlines(item.inlines, font: font, ctx: ctx, into: &attrs)
                if let htmlStart = item.htmlStart, NSMaxRange(item.contentRange) > htmlStart {
                    attrs.append((NSRange(location: htmlStart, length: NSMaxRange(item.contentRange) - htmlStart),
                                  [.font: ctx.codeFont, .spellingState: 0]))
                }
            }

        case .codeBlock(let range):
            styleCodeBlock(range: range, ctx: ctx, into: &attrs)
        case .htmlBlock(let range):
            styleHTMLBlock(range: range, ctx: ctx, into: &attrs)
        case .listCodeBlock(let range):
            styleListCodeBlock(range: range, ctx: ctx, into: &attrs)
        case .thematicBreak(let range):
            styleThematicBreak(range: range, ctx: ctx, into: &attrs)
        case .frontMatter(let block):
            styleFrontMatter(block, ctx: ctx, into: &attrs)
        case .ext(let node):
            styleExtensionBlock(node, font: font, ctx: ctx, into: &attrs)
        case .blockLatex, .table, .blank:
            break   // NSImage rendering ported next
        }
    }

    /// Extension fenced block: the extension supplies content ATTRIBUTES only;
    /// they cover the WHOLE block (fence lines included) so the block reads as
    /// one cohesive band — the hidden fences would otherwise sit as uncolored
    /// blank rows above and below the body. Fence lines then mute while the
    /// caret is inside the block and hide otherwise (mirroring code fences —
    /// clear color, unchanged font, so the line keeps its height and layout
    /// stays stable across the active flip).
    private static func styleExtensionBlock(_ node: ExtensionBlockNode, font: NSFont, ctx: Ctx, into attrs: inout [StyledRange]) {
        if let ext = ctx.extensionsByID[node.extensionID] {
            var block = node.range
            // Keep the block's trailing newline out, so the band doesn't
            // bleed a full-width background onto the following line.
            while block.length > 0 {
                let last = ctx.ns.character(at: NSMaxRange(block) - 1)
                guard last == 0x0A || last == 0x0D else { break }
                block.length -= 1
            }
            if block.length > 0 {
                attrs.append((block, ext.contentAttributes(theme: ctx.theme)))
            }
        }
        let markerAttrs: [NSAttributedString.Key: Any] = ctx.isActive(node.range)
            ? [.foregroundColor: ctx.theme.mutedText]
            : [.foregroundColor: NSColor.clear]
        attrs.append((node.openFence, markerAttrs))
        if let close = node.closeFence { attrs.append((close, markerAttrs)) }
        styleInlines(node.inlines, font: font, ctx: ctx, into: &attrs)
    }

    private static func styleFrontMatter(_ block: FrontMatterBlock, ctx: Ctx, into attrs: inout [StyledRange]) {
        var visible = block.range
        while visible.length > 0 {
            let last = ctx.ns.character(at: NSMaxRange(visible) - 1)
            guard last == 0x0A || last == 0x0D else { break }
            visible.length -= 1
        }
        let lineHeight = ceil(ctx.codeFont.ascender - ctx.codeFont.descender + ctx.codeFont.leading)
        let linePara = NSMutableParagraphStyle()
        linePara.minimumLineHeight = lineHeight
        linePara.maximumLineHeight = lineHeight
        linePara.paragraphSpacing = 0
        linePara.paragraphSpacingBefore = 0
        attrs.append((block.range, [.paragraphStyle: linePara]))
        let lastPara = NSMutableParagraphStyle()
        lastPara.setParagraphStyle(linePara)
        lastPara.paragraphSpacing = ctx.baseParagraphSpacing
        attrs.append((ctx.ns.paragraphRange(for: block.closeFence), [.paragraphStyle: lastPara]))
        attrs.append((visible, [.font: ctx.codeFont, .foregroundColor: ctx.theme.mutedText, .spellingState: 0]))
        attrs.append((block.openFence, [.foregroundColor: ctx.theme.disabledText]))
        attrs.append((block.closeFence, [.foregroundColor: ctx.theme.disabledText]))
    }

    /// Per-line blockquote: indent, mute content, hide/show `>` markers, tag first char with bar level.
    private static func applyListLineIndent(_ ps: NSMutableParagraphStyle, whitespace wsRange: NSRange, markerWidth: CGFloat,
                                            rightAligned: Bool, depth: Int, base: CGFloat, ctx: Ctx) -> CGFloat {
        let column = ListGeometry.markerColumnWidth(for: ctx.baseFont, style: ctx.config.lists)
        let columnStart = base + CGFloat(depth) * ListGeometry.nestingIndent(for: ctx.baseFont, style: ctx.config.lists)
        let lead = rightAligned ? max(0, column - markerWidth) : 0
        let markerStart = columnStart + lead
        var tabCount = 0
        var markerX = markerStart
        for index in wsRange.location ..< NSMaxRange(wsRange) where ctx.ns.character(at: index) == 0x09 {
            tabCount += 1
        }
        if tabCount > 0 {
            ps.tabStops = (1 ... tabCount).map {
                NSTextTab(textAlignment: .left,
                          location: $0 == tabCount ? markerStart : base + (columnStart - base) * CGFloat($0) / CGFloat(tabCount))
            }
            ps.firstLineHeadIndent = base
        } else {
            ps.tabStops = []
            let whitespaceWidth = wsRange.length > 0 ? HeadingHelpers.textWidth(ctx.ns.substring(with: wsRange), font: ctx.baseFont) : 0
            ps.firstLineHeadIndent = max(base, markerStart - whitespaceWidth)
            markerX = max(markerStart, base + whitespaceWidth)
        }
        let markerGap = max(0, column - lead - markerWidth)
        ps.headIndent = markerX + markerWidth + markerGap
        return markerGap
    }

    private struct QuotedListItem {
        let depth: Int
        let marker: NSRange
        let markerGroup: NSRange
        let ordered: Bool
        let markerGap: CGFloat
        let followsListLine: Bool
    }

    private struct QuotedListOwner {
        let whitespace: NSRange
        let markerGroup: NSRange
        let ordered: Bool
        let depth: Int
        let level: Int
        var contentX: CGFloat?
    }

    private static func quoteTextIndent(level: Int) -> CGFloat {
        let indentPerLevel = MarkdownTextLayoutFragment.blockquoteIndentPerLevel
        return CGFloat(level) * indentPerLevel + indentPerLevel * 0.5
    }

    private static func quotedItemIndent(_ paragraph: NSMutableParagraphStyle, owner: QuotedListOwner, ctx: Ctx) -> CGFloat {
        let markerWidth = HeadingHelpers.textWidth(ctx.ns.substring(with: owner.markerGroup), font: ctx.baseFont)
        return applyListLineIndent(paragraph, whitespace: owner.whitespace, markerWidth: markerWidth,
                                   rightAligned: owner.ordered, depth: owner.depth, base: quoteTextIndent(level: owner.level), ctx: ctx)
    }

    private static func advanceQuotedList(_ tracker: inout QuoteListGeometry.Tracker, owners: inout [QuotedListOwner],
                                          quote: QuoteListGeometry.Line, lazy: Bool, html: QuoteLineRole?, styled: Bool, ctx: Ctx)
        -> (paragraph: NSMutableParagraphStyle?, item: QuotedListItem?, ownerContentX: CGFloat?) {
        let step = tracker.advance(quote, in: ctx.ns, paragraphContinuation: lazy, html: html)
        switch step {
        case .blank, .plain:
            owners.removeSubrange(min(owners.count, tracker.contentColumns.count)...)
            return (nil, nil, nil)
        case let .item(depth, whitespace, marker, markerGroup, ordered, followsListLine):
            owners.removeSubrange(min(owners.count, depth)...)
            owners.append(QuotedListOwner(whitespace: whitespace, markerGroup: markerGroup, ordered: ordered,
                                          depth: depth, level: quote.level, contentX: nil))
            guard styled else { return (nil, nil, nil) }
            let paragraph = NSMutableParagraphStyle()
            let markerGap = quotedItemIndent(paragraph, owner: owners[owners.count - 1], ctx: ctx)
            owners[owners.count - 1].contentX = paragraph.headIndent
            return (paragraph, QuotedListItem(depth: depth, marker: marker, markerGroup: markerGroup, ordered: ordered,
                                              markerGap: markerGap, followsListLine: followsListLine), nil)
        case let .continuation(ownerDepth, whitespace):
            owners.removeSubrange(min(owners.count, ownerDepth + 1)...)
            guard styled, ownerDepth < owners.count else { return (nil, nil, nil) }
            let ownerX: CGFloat
            if let cached = owners[ownerDepth].contentX {
                ownerX = cached
            } else {
                let measured = NSMutableParagraphStyle()
                _ = quotedItemIndent(measured, owner: owners[ownerDepth], ctx: ctx)
                owners[ownerDepth].contentX = measured.headIndent
                ownerX = measured.headIndent
            }
            let base = quoteTextIndent(level: quote.level)
            let paragraph = NSMutableParagraphStyle()
            if (whitespace.location ..< NSMaxRange(whitespace)).contains(where: { ctx.ns.character(at: $0) == 0x09 }) {
                paragraph.tabStops = [NSTextTab(textAlignment: .left, location: ownerX)]
                paragraph.firstLineHeadIndent = base
                paragraph.headIndent = ownerX
            } else {
                let whitespaceWidth = whitespace.length > 0 ? HeadingHelpers.textWidth(ctx.ns.substring(with: whitespace), font: ctx.baseFont) : 0
                paragraph.tabStops = []
                paragraph.firstLineHeadIndent = max(base, ownerX - whitespaceWidth)
                paragraph.headIndent = paragraph.firstLineHeadIndent + whitespaceWidth
            }
            return (paragraph, nil, ownerX)
        }
    }

    private static func headingFontAndLineHeight(level: Int, ctx: Ctx) -> (font: NSFont, lineHeight: CGFloat) {
        let multiplier = ctx.config.headings.fontMultiplier(for: level)
        let headingBase = NSFont.named(ctx.fontName, size: ctx.baseFont.pointSize * multiplier)
            ?? .systemFont(ofSize: ctx.baseFont.pointSize * multiplier)
        let headingFont = adding(.bold, to: headingBase)
        return (headingFont, ceil(headingFont.pointSize * 1.15))
    }

    private static func inlineStart(_ node: InlineNode) -> Int {
        switch node {
        case .text(let range): return range.location
        case .code(let range, _), .emphasis(_, let range, _, _), .link(let range, _, _, _, _, _), .image(let range, _, _, _),
             .wikiLink(let range, _, _, _), .imageEmbed(let range, _, _), .inlineLatex(let range, _, _), .escape(let range, _, _):
            return range.location
        case .ext(let node): return node.range.location
        }
    }

    private static func styleQuotedHeadingLine(_ role: QuoteLineRole, contentRange: NSRange, item: QuotedListItem?, active: Bool,
                                               para: NSMutableParagraphStyle, ctx: Ctx, into attrs: inout [StyledRange]) {
        let (headingFont, lineHeight) = headingFontAndLineHeight(level: role.headingLevel, ctx: ctx)
        para.minimumLineHeight = lineHeight
        para.maximumLineHeight = lineHeight
        let end = NSMaxRange(contentRange)
        var textStart = max(contentRange.location, item.map { NSMaxRange($0.markerGroup) } ?? contentRange.location)
        while textStart < end, ctx.ns.character(at: textStart) == 0x20 || ctx.ns.character(at: textStart) == 0x09 { textStart += 1 }
        guard textStart < end else { return }
        var marker: NSRange?
        switch role.kind {
        case .setextUnderline:
            var markerEnd = end
            while markerEnd > textStart, ctx.ns.character(at: markerEnd - 1) == 0x20 || ctx.ns.character(at: markerEnd - 1) == 0x09 { markerEnd -= 1 }
            marker = NSRange(location: textStart, length: markerEnd - textStart)
        case .atxHeading:
            attrs.append((NSRange(location: textStart, length: end - textStart), [.font: headingFont]))
            var markerEnd = textStart
            while markerEnd < end, ctx.ns.character(at: markerEnd) == 0x23 { markerEnd += 1 }
            while markerEnd < end, ctx.ns.character(at: markerEnd) == 0x20 || ctx.ns.character(at: markerEnd) == 0x09 { markerEnd += 1 }
            if markerEnd > textStart { marker = NSRange(location: textStart, length: markerEnd - textStart) }
        case .setextText:
            attrs.append((NSRange(location: textStart, length: end - textStart), [.font: headingFont]))
        case .continuation, .htmlStart, .html:
            break
        }
        guard let marker else { return }
        attrs.append((marker, [.foregroundColor: ctx.theme.headingMarker]))
        if !active { shrink([marker], ctx: ctx, into: &attrs) }
    }

    private static func styleBlockquote(range: NSRange, roles: [Int: QuoteLineRole], ctx: Ctx, into attrs: inout [StyledRange], hiddenMarkers: inout [StyledRange]) {
        let end = min(NSMaxRange(range), ctx.scopedRanges.map { scopes in
            scopes.filter { NSIntersectionRange($0, range).length > 0 }.map { NSMaxRange($0) }.max() ?? range.location
        } ?? NSMaxRange(range))
        var tracker = QuoteListGeometry.Tracker()
        var owners: [QuotedListOwner] = []
        var lineStart = QuoteListGeometry.runStart(beforeLineAt: ctx.ns.lineRange(for: NSRange(location: range.location, length: 0)).location, in: ctx.ns)
        while lineStart < end {
            let line = ctx.ns.lineRange(for: NSRange(location: lineStart, length: 0))
            lineStart = NSMaxRange(line)
            let role = roles.isEmpty ? nil : roles[line.location]
            guard let quote = QuoteListGeometry.line(at: line.location, in: ctx.ns, role: role) else { continue }
            let styled = line.location >= range.location && ctx.inScope(line)
            let enteringState = tracker.signature
            let listed = advanceQuotedList(&tracker, owners: &owners, quote: quote, lazy: role?.kind == .continuation, html: role, styled: styled, ctx: ctx)
            guard styled else { continue }
            let markerRange = quote.markerRange
            let contentRange = quote.contentRange
            let tokenRange = quote.tokenRange

            let textIndent = quoteTextIndent(level: quote.level)
            let para = NSMutableParagraphStyle()
            if tracker.lineIsCode, tracker.lineCodeStart == nil {
                let codeIndent = (listed.ownerContentX ?? textIndent) + ctx.config.codeBlock.horizontalIndent
                para.firstLineHeadIndent = codeIndent
                para.headIndent = codeIndent
                para.tabStops = []
                para.lineBreakMode = .byCharWrapping
            } else {
                para.firstLineHeadIndent = listed.paragraph?.firstLineHeadIndent ?? textIndent
                para.headIndent = listed.paragraph?.headIndent ?? textIndent
                if let tabStops = listed.paragraph?.tabStops, !tabStops.isEmpty { para.tabStops = tabStops }
            }
            let lineHeight = ctx.baseLineHeight + ctx.config.blockquote.extraLineHeight
            para.minimumLineHeight = lineHeight
            para.maximumLineHeight = lineHeight
            let endsQuote = QuoteListGeometry.line(at: NSMaxRange(line), in: ctx.ns) == nil
                && roles[NSMaxRange(line)] == nil
            para.paragraphSpacing = endsQuote ? ctx.baseParagraphSpacing : 0
            para.paragraphSpacingBefore = listed.item?.followsListLine == true
                ? ctx.baseFont.pointSize * ctx.config.lists.itemSpacingInEms : 0
            if contentRange.length > 0 {
                attrs.append((contentRange, [.foregroundColor: ctx.theme.mutedText]))
            }
            if let role, role.isHeading, !tracker.lineIsCode {
                styleQuotedHeadingLine(role, contentRange: contentRange, item: listed.item, active: ctx.isActive(tokenRange),
                                       para: para, ctx: ctx, into: &attrs)
            }
            attrs.append((ctx.ns.paragraphRange(for: tokenRange), [.paragraphStyle: para]))
            if let codeStart = tracker.lineCodeStart, codeStart < NSMaxRange(contentRange) {
                attrs.append((NSRange(location: codeStart, length: NSMaxRange(contentRange) - codeStart), [.font: ctx.codeFont, .spellingState: 0]))
            } else if tracker.lineIsCode {
                styleQuotedCodeLine(contentRange, containerColumn: tracker.codeContainerColumn, isFence: tracker.lineIsFence,
                                    active: ctx.isActive(tokenRange), ctx: ctx, into: &attrs)
            }
            if markerRange.length > 0 {
                if ctx.isActive(tokenRange) {
                    attrs.append((markerRange, [.foregroundColor: ctx.theme.mutedText]))
                } else {
                    hiddenMarkers.append((markerRange, [.foregroundColor: NSColor.clear, .font: ctx.inlineMarkerFont]))
                }
            }
            if let item = listed.item, !item.ordered, item.marker.length > 0 {
                attrs.append((item.marker, [.listDepth: item.depth]))
                if item.markerGap > 0 {
                    attrs.append((NSRange(location: NSMaxRange(item.marker) - 1, length: 1), [.kern: item.markerGap]))
                }
                if !NSLocationInRange(ctx.caret, item.markerGroup) {
                    attrs.append((item.marker, [.bulletMarker: true, .foregroundColor: NSColor.clear]))
                }
            }
            attrs.append((tokenRange, [.blockquoteLevel: quote.level, .quoteListState: enteringState]))
        }
    }

    private static func styleQuotedCodeLine(_ contentRange: NSRange, containerColumn: Int, isFence: Bool, active: Bool,
                                            ctx: Ctx, into attrs: inout [StyledRange]) {
        let end = NSMaxRange(contentRange)
        var index = contentRange.location
        var column = 0
        while index < end, column < containerColumn {
            let unit = ctx.ns.character(at: index)
            guard unit == 0x20 || unit == 0x09 else { break }
            column += unit == 0x09 ? 4 - column % 4 : 1
            index += 1
        }
        if index > contentRange.location {
            attrs.append((NSRange(location: contentRange.location, length: index - contentRange.location),
                          [.font: ctx.inlineMarkerFont, .foregroundColor: NSColor.clear]))
        }
        guard index < end else { return }
        let code = NSRange(location: index, length: end - index)
        attrs.append((code, [.font: ctx.codeFont, .spellingState: 0]))
        if isFence {
            var fenceStart = index
            while fenceStart < end, ctx.ns.character(at: fenceStart) == 0x20 || ctx.ns.character(at: fenceStart) == 0x09 { fenceStart += 1 }
            attrs.append((NSRange(location: fenceStart, length: end - fenceStart),
                          [.foregroundColor: active ? ctx.theme.mutedText : NSColor.clear]))
        }
    }

    private static func styleHTMLBlock(range: NSRange, ctx: Ctx, into attrs: inout [StyledRange]) {
        var visible = range
        while visible.length > 0 {
            let last = ctx.ns.character(at: NSMaxRange(visible) - 1)
            guard last == 0x0A || last == 0x0D else { break }
            visible.length -= 1
        }
        guard visible.length > 0 else { return }
        attrs.append((visible, [
            .font: ctx.codeFont, .backgroundColor: ctx.codeBackground, .paragraphStyle: ctx.codeParagraphStyle, .spellingState: 0,
        ]))
    }

    private static func styleCodeBlock(range: NSRange, ctx: Ctx, into attrs: inout [StyledRange]) {
        let parts = codeBlockParts(range, ctx.ns)
        attrs.append((parts.codeRange, [
            .font: ctx.codeFont, .backgroundColor: ctx.codeBackground, .paragraphStyle: ctx.codeParagraphStyle,
        ]))
        // Suppress spell-check underlines on the whole fenced block — code is not prose.
        attrs.append((parts.codeRange, [.spellingState: 0]))
        let codeContent = ctx.ns.substring(with: parts.content)
        if !codeContent.isEmpty,
           let highlighted = ctx.config.services.syntaxHighlighter.highlight(code: codeContent, language: parts.language) {
            highlighted.enumerateAttributes(in: NSRange(location: 0, length: highlighted.length)) { a, r, _ in
                guard let fg = a[.foregroundColor] else { return }
                attrs.append((NSRange(location: parts.content.location + r.location, length: r.length), [.foregroundColor: fg]))
            }
        }
        // Use the whole block range (not codeRange): an incomplete fence collapses codeRange to the ```.
        let markerAttrs: [NSAttributedString.Key: Any] = ctx.isActive(range)
            ? [.foregroundColor: ctx.theme.mutedText, .font: ctx.codeFont]
            : [.foregroundColor: NSColor.clear, .font: ctx.codeFont]   // hiddenMarkerFont == codeFont
        attrs.append((parts.openFence, markerAttrs))
        attrs.append((parts.closeFence, markerAttrs))
    }

    private static func styleListCodeBlock(range: NSRange, ctx: Ctx, into attrs: inout [StyledRange]) {
        let parts = codeBlockParts(range, ctx.ns)
        let openLine = ctx.ns.lineRange(for: NSRange(location: range.location, length: 0))
        let fenceColumn = FencedCodeLines.fenceRun(in: openLine, ns: ctx.ns)?.column ?? 0
        var contentX: CGFloat = 0
        var containerColumn = 0
        if let owner = listCodeOwner(beforeLineAt: openLine.location, fenceColumn: fenceColumn, ns: ctx.ns, itemStarts: ctx.itemStarts) {
            containerColumn = owner.contentColumn
            let ownerItem = DocumentAST.listItemHeader(owner.line, ctx.ns)
            var scratch: [StyledRange] = []
            contentX = styleListItem(ownerItem, displayNumber: ctx.orderedDisplayNumbers[ownerItem.marker.location],
                                     paragraphSpacing: 0, ctx: ctx, into: &scratch) ?? 0
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.setParagraphStyle(ctx.codeParagraphStyle)
        paragraph.firstLineHeadIndent = contentX + ctx.config.codeBlock.horizontalIndent
        paragraph.headIndent = contentX + ctx.config.codeBlock.horizontalIndent
        attrs.append((parts.codeRange, [
            .font: ctx.codeFont, .backgroundColor: ctx.codeBackground, .paragraphStyle: paragraph, .spellingState: 0,
        ]))
        let lastParagraph = NSMutableParagraphStyle()
        lastParagraph.setParagraphStyle(paragraph)
        lastParagraph.paragraphSpacing = ctx.baseParagraphSpacing
        attrs.append((ctx.ns.lineRange(for: NSRange(location: max(range.location, NSMaxRange(range) - 1), length: 0)),
                      [.paragraphStyle: lastParagraph]))
        let codeContent = ctx.ns.substring(with: parts.content)
        if !codeContent.isEmpty,
           let highlighted = ctx.config.services.syntaxHighlighter.highlight(code: codeContent, language: parts.language) {
            highlighted.enumerateAttributes(in: NSRange(location: 0, length: highlighted.length)) { a, r, _ in
                guard let fg = a[.foregroundColor] else { return }
                attrs.append((NSRange(location: parts.content.location + r.location, length: r.length), [.foregroundColor: fg]))
            }
        }
        let markerAttrs: [NSAttributedString.Key: Any] = ctx.isActive(range)
            ? [.foregroundColor: ctx.theme.mutedText, .font: ctx.codeFont]
            : [.foregroundColor: NSColor.clear, .font: ctx.codeFont]
        attrs.append((parts.openFence, markerAttrs))
        if parts.closeFence.length > 0 { attrs.append((parts.closeFence, markerAttrs)) }
        var lineStart = range.location
        let end = NSMaxRange(range)
        while lineStart < end {
            let line = ctx.ns.lineRange(for: NSRange(location: lineStart, length: 0))
            var index = line.location
            var column = 0
            while index < NSMaxRange(line), column < containerColumn {
                let unit = ctx.ns.character(at: index)
                guard unit == 0x20 || unit == 0x09 else { break }
                column += unit == 0x09 ? 4 - column % 4 : 1
                index += 1
            }
            if index > line.location {
                attrs.append((NSRange(location: line.location, length: index - line.location),
                              [.font: ctx.inlineMarkerFont, .foregroundColor: NSColor.clear]))
            }
            lineStart = NSMaxRange(line)
        }
    }

    private static func listCodeOwner(beforeLineAt location: Int, fenceColumn: Int, ns: NSString,
                                      itemStarts: ListItemStarts?) -> (line: NSRange, contentColumn: Int)? {
        var cursor = location
        var linesRead = 0
        while cursor > 0, linesRead < 4096 {
            let line = ns.lineRange(for: NSRange(location: cursor - 1, length: 0))
            if itemStarts?.startsItem(line) ?? true,
               let columns = ListGeometry.columns(ofLineAt: line.location, in: ns), columns.content <= fenceColumn {
                return (line, columns.content)
            }
            cursor = line.location
            linesRead += 1
        }
        return nil
    }

    private static func codeBlockParts(_ range: NSRange, _ ns: NSString)
        -> (codeRange: NSRange, openFence: NSRange, content: NSRange, closeFence: NSRange, language: String?) {
        let start = range.location
        let end = NSMaxRange(range)
        let openLine = NSIntersectionRange(ns.lineRange(for: NSRange(location: start, length: 0)), range)
        let openEnd = NSMaxRange(openLine)
        let opening = FencedCodeLines.fenceRun(in: openLine, ns: ns)
        let fenceStart = opening?.start ?? start
        let openFence = NSRange(location: fenceStart, length: openEnd - fenceStart)
        var language: String?
        if let opening {
            let infoStart = opening.start + opening.length
            let raw = ns.substring(with: NSRange(location: infoStart, length: max(0, openEnd - infoStart)))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            language = raw.isEmpty ? nil : raw
        }
        let lastLine = ns.lineRange(for: NSRange(location: max(start, end - 1), length: 0))
        if let opening, lastLine.location >= openEnd, FencedCodeLines.closes(opening, line: lastLine, ns: ns),
           let closing = FencedCodeLines.fenceRun(in: lastLine, ns: ns) {
            let closeFence = NSRange(location: closing.start, length: closing.length)
            return (NSRange(location: start, length: NSMaxRange(closeFence) - start), openFence,
                    NSRange(location: openEnd, length: lastLine.location - openEnd), closeFence, language)
        }
        var contentEnd = end
        while contentEnd > openEnd, ns.character(at: contentEnd - 1) == 0x0A || ns.character(at: contentEnd - 1) == 0x0D { contentEnd -= 1 }
        var openContentEnd = openEnd
        while openContentEnd > start, ns.character(at: openContentEnd - 1) == 0x0A || ns.character(at: openContentEnd - 1) == 0x0D { openContentEnd -= 1 }
        let codeEnd = max(contentEnd, openContentEnd)
        return (NSRange(location: start, length: codeEnd - start), openFence,
                NSRange(location: openEnd, length: max(0, contentEnd - openEnd)), NSRange(location: codeEnd, length: 0), language)
    }

    // MARK: - Inlines (composing)

    private static func styleInlines(_ nodes: [InlineNode], font: NSFont, ctx: Ctx, into attrs: inout [StyledRange]) {
        for node in nodes {
            switch node {
            case .text:
                break

            case .emphasis(let kind, let range, let markers, let children):
                let composed = adding(traits(for: kind), to: font)
                attrs.append((content(of: markers), [.font: composed]))
                if ctx.isActive(range) {
                    for marker in markers { attrs.append((marker, [.foregroundColor: ctx.theme.mutedText])) }
                }
                styleInlines(children, font: composed, ctx: ctx, into: &attrs)

            case .ext(let node):
                // Directives come through the same node shape under a reserved
                // id namespace. They compose a font TRANSFORM over the
                // inherited font and hand it down, so emphasis nested in the
                // body keeps both (`@font(size: 18){**bold**}` is bold AND
                // 18pt). Non-directive nodes fall through unchanged.
                if let bodyFont = directiveBodyFont(for: node, font: font, ctx: ctx, into: &attrs) {
                    if ctx.isActive(node.range) {
                        for marker in node.markers { attrs.append((marker, [.foregroundColor: ctx.theme.mutedText])) }
                    }
                    styleInlines(node.children, font: bodyFont, ctx: ctx, into: &attrs)
                    break
                }
                // Extension-contributed span: the extension supplies content
                // ATTRIBUTES only; every range comes from the parser, so a
                // misbehaving extension can restyle its own span at worst.
                if let ext = ctx.extensionsByID[node.extensionID] {
                    attrs.append((node.contentRange, ext.contentAttributes(theme: ctx.theme)))
                }
                if ctx.isActive(node.range) {
                    for marker in node.markers { attrs.append((marker, [.foregroundColor: ctx.theme.mutedText])) }
                }
                styleInlines(node.children, font: font, ctx: ctx, into: &attrs)

            case .code(let range, let contentRange):
                attrs.append((contentRange, [.font: ctx.codeFont, .backgroundColor: ctx.codeBackground]))
                // Suppress spell-check underlines on inline `code` spans (markers + content).
                attrs.append((range, [.spellingState: 0]))
                let markerAttrs: [NSAttributedString.Key: Any] = ctx.isActive(range)
                    ? [.foregroundColor: ctx.theme.mutedText, .font: ctx.codeFont]
                    : [.foregroundColor: ctx.theme.mutedText.withAlphaComponent(ctx.config.markers.inlineCodeMarkerAlpha),
                       .font: ctx.inlineMarkerFont]
                for marker in markers(of: range, content: contentRange) { attrs.append((marker, markerAttrs)) }

            case .link(let range, let textRange, let url, let markers, let children, let destination):
                styleLink(range: range, textRange: textRange, url: url, destination: destination, markers: markers, children: children, font: font, ctx: ctx, into: &attrs)

            case .wikiLink(let range, let name, _, let markers):
                styleWikiLink(range: range, name: name, markers: markers, ctx: ctx, into: &attrs)

            case .image, .imageEmbed, .inlineLatex, .escape:
                break   // ported in later increments
            }
        }
    }

    private static func styleLink(
        range: NSRange, textRange: NSRange, url urlRange: NSRange, destination: String?, markers: [NSRange],
        children: [InlineNode], font: NSFont, ctx: Ctx, into attrs: inout [StyledRange]
    ) {
        attrs.append((range, [.spellingState: 0]))
        var urlString = destination ?? ctx.ns.substring(with: urlRange)
        if !urlString.contains("://"), !urlString.hasPrefix("mailto:"), !urlString.hasPrefix("tel:") { urlString = "https://\(urlString)" }
        let isActive = !markers.isEmpty && ctx.isActive(range)
        if !ctx.config.link.mutesRevealedLink {
            if let url = URL(string: urlString), url.host?.isEmpty == false || url.scheme == "mailto" || url.scheme == "tel" {
                if isActive {
                    attrs.append((range, [.foregroundColor: ctx.theme.link]))
                } else {
                    attrs.append((textRange, [.link: url, .underlineStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: ctx.theme.link]))
                }
            }
            styleInlines(children, font: font, ctx: ctx, into: &attrs)
            return
        }
        if let url = URL(string: urlString) {
            if isActive {
                attrs.append((textRange, [
                    .foregroundColor: ctx.theme.link.withAlphaComponent(ctx.config.link.activeLinkAlpha),
                ]))
            } else {
                attrs.append((textRange, [
                    .link: url,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .foregroundColor: ctx.theme.link,
                ]))
            }
        }
        for marker in markers { attrs.append((marker, [.foregroundColor: ctx.theme.mutedText])) }
        // The target is syntax, revealed with its brackets and muted like them —
        // at body color it is louder than the label it belongs to.
        if isActive { attrs.append((urlRange, [.foregroundColor: ctx.theme.mutedText])) }
        styleInlines(children, font: font, ctx: ctx, into: &attrs)
    }

    private static func styleWikiLink(
        range: NSRange, name: NSRange, markers: [NSRange], ctx: Ctx, into attrs: inout [StyledRange]
    ) {
        attrs.append((range, [.spellingState: 0]))
        let nodeName = ctx.ns.substring(with: name)
        let linkID = ctx.wikiLinkID(range)
        var contentAttrs: [NSAttributedString.Key: Any] = [:]
        if let linkID { contentAttrs[.wikiLinkID] = linkID }
        if !ctx.isActive(range) {
            // Resolve by the stable UUID when present 
            let exists = ctx.config.services.wikiLinks.resolve(displayName: linkID ?? nodeName, range: name)?.exists ?? false
            if exists {
                contentAttrs[.link] = linkID ?? nodeName
            } else {
                contentAttrs[.foregroundColor] = ctx.theme.disabledText
            }
        }
        if !contentAttrs.isEmpty { attrs.append((name, contentAttrs)) }
        for marker in markers { attrs.append((marker, [.foregroundColor: ctx.theme.mutedText])) }
    }

    // MARK: - Marker shrinking (hide syntax of inactive nodes)

    /// Collapse inactive nodes' markers to a tiny kerned font so syntax vanishes; code/LaTeX skip themselves.
    private static func shrinkInactiveMarkers(in blocks: [BlockNode], ctx: Ctx, into attrs: inout [StyledRange]) {
        for block in blocks where ctx.inScope(block.range) {
            switch block {
            case .heading(_, let range, let markers, let inlines):
                if !ctx.isActive(range) { shrink(markers, ctx: ctx, into: &attrs) }
                shrinkInlineMarkers(inlines, ctx: ctx, into: &attrs)
            case .paragraph(_, let inlines), .blockquote(_, let inlines):
                shrinkInlineMarkers(inlines, ctx: ctx, into: &attrs)
            case .list(_, let items):
                // Phase A: shrink only inline markers; the list marker is hidden by the bullet/task pass.
                for item in items { shrinkInlineMarkers(item.inlines, ctx: ctx, into: &attrs) }
            case .ext(let node):
                shrinkInlineMarkers(node.inlines, ctx: ctx, into: &attrs)
            case .codeBlock, .listCodeBlock, .htmlBlock, .blockLatex, .table, .thematicBreak, .blank, .frontMatter:
                break
            }
        }
    }

    /// Shrink inactive markers; an active ancestor reveals its whole subtree via `forceReveal`.
    private static func shrinkInlineMarkers(_ nodes: [InlineNode], ctx: Ctx, forceReveal: Bool = false, into attrs: inout [StyledRange]) {
        for node in nodes {
            switch node {
            case .emphasis(_, let range, let markers, let children):
                let active = forceReveal || ctx.isActive(range)
                if !active { shrink(markers, ctx: ctx, into: &attrs) }
                shrinkInlineMarkers(children, ctx: ctx, forceReveal: active, into: &attrs)
            case .ext(let node):
                let active = forceReveal || ctx.isActive(node.range)
                if !active { shrink(node.markers, ctx: ctx, into: &attrs) }
                shrinkInlineMarkers(node.children, ctx: ctx, forceReveal: active, into: &attrs)
            case .link(let range, _, _, let markers, let children, _):
                let active = forceReveal || ctx.isActive(range)
                if !active {
                    shrink(markers, ctx: ctx, into: &attrs)
                    if markers.count >= 4 {   // also hide the "(url)" run
                        let hide = NSRange(location: markers[2].location,
                                           length: NSMaxRange(markers[3]) - markers[2].location)
                        attrs.append((hide, [.font: ctx.inlineMarkerFont, .foregroundColor: NSColor.clear]))
                    }
                }
                shrinkInlineMarkers(children, ctx: ctx, forceReveal: active, into: &attrs)
            case .wikiLink(let range, _, _, let markers):
                if !(forceReveal || ctx.isActive(range)) { shrink(markers, ctx: ctx, into: &attrs) }
            case .image(let range, _, _, let markers):
                if !(forceReveal || ctx.isActive(range)) { shrink(markers, ctx: ctx, into: &attrs) }
            case .escape(let range, _, let marker):
                if !(forceReveal || ctx.isActive(range)) { shrink([marker], ctx: ctx, into: &attrs) }
            case .text, .code, .imageEmbed, .inlineLatex:
                break   // own marker handling / not shrunk
            }
        }
    }

    private static func shrink(_ markers: [NSRange], ctx: Ctx, into attrs: inout [StyledRange]) {
        for marker in markers {
            attrs.append((marker, [.font: ctx.inlineMarkerFont, .kern: -ctx.inlineMarkerFont.pointSize]))
        }
    }

    // MARK: - Helpers

    private static func traits(for kind: EmphasisKind) -> NSFontDescriptor.SymbolicTraits {
        switch kind {
        case .italic: return .italic
        case .bold: return .bold
        case .boldItalic: return [.bold, .italic]
        }
    }

    private static func adding(_ extra: NSFontDescriptor.SymbolicTraits, to font: NSFont) -> NSFont {
        let merged = font.fontDescriptor.symbolicTraits.union(extra)
        return NSFont(descriptor: (font.fontDescriptor.withSymbolicTraits(merged) as NSFontDescriptor?) ?? font.fontDescriptor, size: font.pointSize) ?? font
    }

    private static func content(of markers: [NSRange]) -> NSRange {
        let start = NSMaxRange(markers[0])
        return NSRange(location: start, length: markers[1].location - start)
    }

    /// The two backtick marker ranges of an inline code span (range minus content).
    private static func markers(of range: NSRange, content: NSRange) -> [NSRange] {
        [
            NSRange(location: range.location, length: content.location - range.location),
            NSRange(location: NSMaxRange(content), length: NSMaxRange(range) - NSMaxRange(content)),
        ]
    }
}
