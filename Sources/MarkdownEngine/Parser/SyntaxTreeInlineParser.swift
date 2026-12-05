import Foundation

extension InlineParser {

    static func syntaxOptions(for registry: ExtensionRegistry) -> MarkdownSyntaxOptions {
        var options: MarkdownSyntaxOptions = [.tables, .footnotes, .taskLists, .autolinkLiterals, .singleTildeSubscript]
        if registry.entries.contains(where: { $0.id == StrikethroughExtension.identifier }) {
            options.insert(.strikethrough)
        }
        return options
    }

    static func syntaxTreeInlines(_ text: String, registry: ExtensionRegistry) -> [InlineNode] {
        let ns = text as NSString
        guard ns.length > 0 else { return [] }
        let options = syntaxOptions(for: registry)
        let tree = MarkdownSyntaxTree.parseKeepingUnclosedFencesLiteral(text, options: options)
        let converter = SyntaxTreeInlineConverter(
            tree: tree,
            ns: ns,
            registry: registry,
            strikethroughFromTree: options.contains(.strikethrough)
        )
        return converter.documentInlines()
    }
}

struct SyntaxTreeInlineConverter {
    let tree: MarkdownSyntaxTree
    let ns: NSString
    let registry: ExtensionRegistry
    let strikethroughFromTree: Bool

    private static let backslash: unichar = 0x5C
    private static let leftBracket: unichar = 0x5B
    private static let rightBracket: unichar = 0x5D
    private static let leftParenthesis: unichar = 0x28
    private static let rightParenthesis: unichar = 0x29
    private static let lessThan: unichar = 0x3C
    private static let greaterThan: unichar = 0x3E
    private static let space: unichar = 0x20
    private static let tab: unichar = 0x09
    private static let lineFeed: unichar = 0x0A
    private static let carriageReturn: unichar = 0x0D
    private static let backtick: unichar = 0x60

    func documentInlines() -> [InlineNode] {
        var collected: [InlineNode] = []
        collectInlines(of: 0, into: &collected)
        let region = NSRange(location: 0, length: ns.length)
        return applySpans(tile(collected, region: region), limit: ns.length)
    }

    private func collectInlines(of index: Int, into collected: inout [InlineNode]) {
        for child in tree.nodes[index].children {
            if Self.isInline(tree.nodes[child].kind) {
                collected.append(contentsOf: convert(child))
            } else {
                collectInlines(of: child, into: &collected)
            }
        }
    }

    private static func isInline(_ kind: MarkdownSyntaxKind) -> Bool {
        switch kind {
        case .text, .code, .html, .inlineHTML, .softBreak, .hardBreak, .taskMarker, .footnoteReference,
             .inlineMath, .displayMath, .emphasis, .strong, .strikethrough, .superscript, .subscript, .link, .image:
            return true
        default:
            return false
        }
    }

    private func convert(_ index: Int) -> [InlineNode] {
        let node = tree.nodes[index]
        let range = node.range
        switch node.kind {
        case .code:
            return [.code(range: range, content: codeContent(range))]
        case .emphasis:
            return [emphasis(index, kind: .italic, markerLength: 1)]
        case .strong:
            return [emphasis(index, kind: .bold, markerLength: 2)]
        case .strikethrough:
            guard strikethroughFromTree, range.length >= 4 else { return unwrap(index, markerLength: 2) }
            let markers = [NSRange(location: range.location, length: 2), NSRange(location: NSMaxRange(range) - 2, length: 2)]
            let content = between(markers)
            return [.ext(ExtensionInlineNode(
                extensionID: StrikethroughExtension.identifier,
                range: range,
                contentRange: content,
                markers: markers,
                children: children(of: index, region: content)
            ))]
        case .subscript, .superscript:
            return unwrap(index, markerLength: 1)
        case .link(let kind, let destination, _):
            return [link(index, kind: kind, destination: destination)]
        case .image(let kind, let destination, _):
            return [image(index, kind: kind, destination: destination)]
        default:
            return range.length > 0 ? [.text(range)] : []
        }
    }

    private func emphasis(_ index: Int, kind: EmphasisKind, markerLength: Int) -> InlineNode {
        let node = tree.nodes[index]
        var resolvedKind = kind
        var length = markerLength
        var contentOwner = index
        if node.children.count == 1 {
            let onlyIndex = node.children[0]
            let only = tree.nodes[onlyIndex]
            let innerLength: Int
            switch only.kind {
            case .strong where kind == .italic: innerLength = 2
            case .emphasis where kind == .bold: innerLength = 1
            default: innerLength = 0
            }
            if innerLength > 0,
               only.range.location == node.range.location + markerLength,
               NSMaxRange(only.range) == NSMaxRange(node.range) - markerLength {
                resolvedKind = .boldItalic
                length = markerLength + innerLength
                contentOwner = onlyIndex
            }
        }
        let range = node.range
        let markers = [
            NSRange(location: range.location, length: length),
            NSRange(location: NSMaxRange(range) - length, length: length),
        ]
        return .emphasis(resolvedKind, range: range, markers: markers,
                         children: children(of: contentOwner, region: between(markers)))
    }

    private func unwrap(_ index: Int, markerLength: Int) -> [InlineNode] {
        let range = tree.nodes[index].range
        guard range.length >= markerLength * 2 else { return [.text(range)] }
        let content = NSRange(location: range.location + markerLength, length: range.length - markerLength * 2)
        return [.text(NSRange(location: range.location, length: markerLength))]
            + children(of: index, region: content)
            + [.text(NSRange(location: NSMaxRange(content), length: markerLength))]
    }

    private func children(of index: Int, region: NSRange) -> [InlineNode] {
        var converted: [InlineNode] = []
        for child in tree.nodes[index].children {
            converted.append(contentsOf: convert(child))
        }
        return tile(converted, region: region)
    }

    private func codeContent(_ range: NSRange) -> NSRange {
        var start = range.location
        var end = NSMaxRange(range)
        var runLength = 0
        while start < end, ns.character(at: start) == Self.backtick { start += 1; runLength += 1 }
        var closing = 0
        while end > start, closing < runLength, ns.character(at: end - 1) == Self.backtick { end -= 1; closing += 1 }
        if end - start >= 2, isLineSpace(ns.character(at: start)), isLineSpace(ns.character(at: end - 1)) {
            var allSpace = true
            for position in start ..< end where !isLineSpace(ns.character(at: position)) { allSpace = false; break }
            if !allSpace { start += 1; end -= 1 }
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    private func isLineSpace(_ character: unichar) -> Bool {
        character == Self.space || character == Self.lineFeed || character == Self.carriageReturn
    }

    private func isWhitespace(_ character: unichar) -> Bool {
        character == Self.space || character == Self.tab || character == Self.lineFeed || character == Self.carriageReturn
    }

    private struct LinkGeometry {
        let textRange: NSRange
        let url: NSRange
        let markers: [NSRange]
    }

    private func link(_ index: Int, kind: MarkdownLinkKind, destination: String) -> InlineNode {
        let range = tree.nodes[index].range
        let geometry = linkGeometry(index, kind: kind, openLength: 1)
        let children = geometry.textRange.length > 0 ? children(of: index, region: geometry.textRange) : []
        return .link(range: range, textRange: geometry.textRange, url: geometry.url,
                     markers: geometry.markers, children: children, destination: destination)
    }

    private func image(_ index: Int, kind: MarkdownLinkKind, destination: String) -> InlineNode {
        let range = tree.nodes[index].range
        let geometry = linkGeometry(index, kind: kind, openLength: 2)
        return .image(range: range, alt: geometry.textRange, url: geometry.url, markers: geometry.markers)
    }

    private func linkGeometry(_ index: Int, kind: MarkdownLinkKind, openLength: Int) -> LinkGeometry {
        let node = tree.nodes[index]
        let range = node.range
        let end = NSMaxRange(range)
        switch kind {
        case .autolink, .email:
            if ns.character(at: range.location) == Self.lessThan, range.length >= 2 {
                let inner = NSRange(location: range.location + 1, length: range.length - 2)
                return LinkGeometry(textRange: inner, url: inner, markers: [
                    NSRange(location: range.location, length: 1),
                    NSRange(location: end - 1, length: 1),
                ])
            }
            return LinkGeometry(textRange: range, url: range, markers: [])
        default:
            break
        }
        let open = NSRange(location: range.location, length: openLength)
        let textStart = NSMaxRange(open)
        let close: Int
        switch kind {
        case .shortcut, .shortcutUnknown:
            close = end - 1
        case .collapsed, .collapsedUnknown:
            close = end - 3
        default:
            close = closingBracket(from: textStart, limit: end, skipping: node.children)
        }
        let textRange = NSRange(location: textStart, length: max(0, close - textStart))
        let closeMarker = NSRange(location: close, length: 1)
        switch kind {
        case .inline:
            let parenthesis = close + 1
            let destination = destinationRange(from: parenthesis + 1, limit: end - 1)
            return LinkGeometry(textRange: textRange, url: destination, markers: [
                open, closeMarker,
                NSRange(location: parenthesis, length: 1),
                NSRange(location: end - 1, length: 1),
            ])
        case .reference, .referenceUnknown:
            let labelOpen = close + 1
            let label = NSRange(location: labelOpen + 1, length: max(0, end - 1 - (labelOpen + 1)))
            return LinkGeometry(textRange: textRange, url: label, markers: [
                open, closeMarker,
                NSRange(location: labelOpen, length: 1),
                NSRange(location: end - 1, length: 1),
            ])
        case .collapsed, .collapsedUnknown:
            return LinkGeometry(textRange: textRange, url: textRange, markers: [
                open, closeMarker,
                NSRange(location: close + 1, length: 1),
                NSRange(location: close + 2, length: 1),
            ])
        default:
            return LinkGeometry(textRange: textRange, url: textRange, markers: [open, closeMarker])
        }
    }

    private func closingBracket(from start: Int, limit: Int, skipping children: [Int]) -> Int {
        let codeRanges = children.compactMap { child -> NSRange? in
            if case .code = tree.nodes[child].kind { return tree.nodes[child].range }
            return nil
        }
        var position = start
        var depth = 0
        while position < limit {
            if let code = codeRanges.first(where: { NSLocationInRange(position, $0) }) {
                position = NSMaxRange(code)
                continue
            }
            let character = ns.character(at: position)
            if character == Self.backslash {
                position += 2
                continue
            }
            if character == Self.leftBracket {
                depth += 1
            } else if character == Self.rightBracket {
                if depth == 0 { return position }
                depth -= 1
            }
            position += 1
        }
        return max(start, limit - 1)
    }

    private func destinationRange(from start: Int, limit: Int) -> NSRange {
        var position = start
        while position < limit, isWhitespace(ns.character(at: position)) { position += 1 }
        guard position < limit else { return NSRange(location: position, length: 0) }
        if ns.character(at: position) == Self.lessThan {
            var scan = position + 1
            while scan < limit {
                let character = ns.character(at: scan)
                if character == Self.backslash { scan += 2; continue }
                if character == Self.greaterThan {
                    return NSRange(location: position + 1, length: scan - position - 1)
                }
                scan += 1
            }
            return NSRange(location: position, length: limit - position)
        }
        var scan = position
        var depth = 0
        while scan < limit {
            let character = ns.character(at: scan)
            if character == Self.backslash { scan += 2; continue }
            if isWhitespace(character) { break }
            if character == Self.leftParenthesis { depth += 1 }
            if character == Self.rightParenthesis {
                if depth == 0 { break }
                depth -= 1
            }
            scan += 1
        }
        return NSRange(location: position, length: min(scan, limit) - position)
    }

    private func tile(_ nodes: [InlineNode], region: NSRange) -> [InlineNode] {
        var result: [InlineNode] = []
        var cursor = region.location
        let regionEnd = NSMaxRange(region)
        func appendText(_ range: NSRange) {
            guard range.length > 0 else { return }
            if case .text(let previous) = result.last, NSMaxRange(previous) == range.location {
                result[result.count - 1] = .text(NSRange(location: previous.location, length: NSMaxRange(range) - previous.location))
            } else {
                result.append(.text(range))
            }
        }
        for node in nodes {
            var range = Self.range(of: node)
            guard NSMaxRange(range) > cursor || range.length == 0 else { continue }
            guard range.location >= cursor else { continue }
            var current = node
            if range.location > cursor {
                let gapEnd = range.location
                if case .text = node,
                   gapEnd - 1 >= cursor,
                   ns.character(at: gapEnd - 1) == Self.backslash,
                   Self.isASCIIPunctuation(ns.character(at: gapEnd)) {
                    appendText(NSRange(location: cursor, length: gapEnd - 1 - cursor))
                    result.append(.escape(
                        range: NSRange(location: gapEnd - 1, length: 2),
                        character: NSRange(location: gapEnd, length: 1),
                        marker: NSRange(location: gapEnd - 1, length: 1)
                    ))
                    range = NSRange(location: gapEnd + 1, length: NSMaxRange(range) - gapEnd - 1)
                    current = .text(range)
                } else {
                    appendText(NSRange(location: cursor, length: gapEnd - cursor))
                }
            }
            if case .text = current {
                appendText(range)
            } else {
                result.append(current)
            }
            cursor = max(cursor, NSMaxRange(range))
        }
        if regionEnd > cursor { appendText(NSRange(location: cursor, length: regionEnd - cursor)) }
        return result
    }

    private static func isASCIIPunctuation(_ character: unichar) -> Bool {
        (character >= 0x21 && character <= 0x2F) || (character >= 0x3A && character <= 0x40)
            || (character >= 0x5B && character <= 0x60) || (character >= 0x7B && character <= 0x7E)
    }

    private func applySpans(_ nodes: [InlineNode], limit: Int) -> [InlineNode] {
        var result: [InlineNode] = []
        var index = 0
        while index < nodes.count {
            guard case .text(let textRange) = nodes[index] else {
                result.append(applySpansInside(nodes[index], limit: limit))
                index += 1
                continue
            }
            var runStart = textRange.location
            var position = textRange.location
            var currentEnd = NSMaxRange(textRange)
            while position < currentEnd {
                guard let (span, closeIndex) = matchSpan(at: position, nodes: nodes, openIndex: index, textEnd: currentEnd, limit: limit) else {
                    position += 1
                    continue
                }
                if position > runStart { result.append(.text(NSRange(location: runStart, length: position - runStart))) }
                result.append(build(span, nodes: nodes, from: index, through: closeIndex, limit: limit))
                index = closeIndex
                guard case .text(let closeText) = nodes[closeIndex] else { break }
                currentEnd = NSMaxRange(closeText)
                position = NSMaxRange(span.fullRange)
                runStart = position
            }
            if currentEnd > runStart { result.append(.text(NSRange(location: runStart, length: currentEnd - runStart))) }
            index += 1
        }
        return result
    }

    private func applySpansInside(_ node: InlineNode, limit: Int) -> InlineNode {
        switch node {
        case .emphasis(let kind, let range, let markers, let children):
            return .emphasis(kind, range: range, markers: markers, children: applySpans(children, limit: limit))
        case .link(let range, let textRange, let url, let markers, let children, let destination):
            return .link(range: range, textRange: textRange, url: url, markers: markers,
                         children: applySpans(children, limit: limit), destination: destination)
        case .ext(let node):
            return .ext(ExtensionInlineNode(extensionID: node.extensionID, range: node.range,
                                            contentRange: node.contentRange, markers: node.markers,
                                            children: applySpans(node.children, limit: limit)))
        default:
            return node
        }
    }

    private func matchSpan(at position: Int, nodes: [InlineNode], openIndex: Int, textEnd: Int, limit: Int) -> (InlineParser.Span, Int)? {
        let character = ns.character(at: position)
        var candidates: [InlineParser.Span] = []
        let next = position + 1 < limit ? ns.character(at: position + 1) : 0
        let afterNext = position + 2 < limit ? ns.character(at: position + 2) : 0
        if character == 0x21, next == Self.leftBracket, afterNext == Self.leftBracket,
           let span = InlineParser.matchImageEmbed(ns, limit, start: position) {
            candidates.append(span)
        } else if character == Self.leftBracket, next == Self.leftBracket,
                  let span = InlineParser.matchWikiLink(ns, limit, start: position) {
            candidates.append(span)
        } else if character == 0x24, next != 0x24,
                  let span = InlineParser.matchInlineLatex(ns, limit, start: position) {
            candidates.append(span)
        }
        if candidates.isEmpty, !registry.directives.isEmpty,
           let match = DirectiveScanner.match(ns, len: limit, at: position, registry: registry.directives) {
            candidates.append(.ext(id: match.nodeID, range: match.range, contentRange: match.contentRange,
                                   markers: match.markers, parsesContent: match.parsesContent))
        }
        if candidates.isEmpty {
            for entry in registry.entries where entry.open.first == character {
                if strikethroughFromTree, entry.id == StrikethroughExtension.identifier { continue }
                if let span = InlineParser.matchExtensionSpan(ns, limit, start: position, entry: entry) {
                    candidates.append(span)
                    break
                }
            }
        }
        for span in candidates {
            if let closeIndex = validate(span, nodes: nodes, openIndex: openIndex, textEnd: textEnd) {
                return (span, closeIndex)
            }
        }
        return nil
    }

    private func validate(_ span: InlineParser.Span, nodes: [InlineNode], openIndex: Int, textEnd: Int) -> Int? {
        let markers = Self.markers(of: span)
        let full = span.fullRange
        guard full.length > 0 else { return nil }
        let opener = markers.first ?? NSRange(location: full.location, length: 1)
        let closer = markers.last ?? NSRange(location: NSMaxRange(full) - 1, length: 1)
        guard NSMaxRange(opener) <= textEnd else { return nil }
        var closeIndex: Int?
        for candidate in openIndex ..< nodes.count {
            let range = Self.range(of: nodes[candidate])
            if range.location > closer.location { break }
            if case .text(let text) = nodes[candidate],
               closer.location >= text.location, NSMaxRange(closer) <= NSMaxRange(text) {
                closeIndex = candidate
                break
            }
        }
        guard let closeIndex else { return nil }
        let opaque: Bool
        switch span {
        case .ext(_, _, _, _, let parsesContent): opaque = !parsesContent
        default: opaque = true
        }
        if closeIndex > openIndex {
            for between in nodes[(openIndex + 1) ..< closeIndex] {
                switch between {
                case .code, .escape: return nil
                case .link, .image: if opaque { return nil }
                default: continue
                }
            }
        }
        return closeIndex
    }

    private func build(_ span: InlineParser.Span, nodes: [InlineNode], from openIndex: Int, through closeIndex: Int, limit: Int) -> InlineNode {
        switch span {
        case .wikiLink(let range, let name, let id, let markers):
            return .wikiLink(range: range, name: name, id: id, markers: markers)
        case .imageEmbed(let range, let target, let markers):
            return .imageEmbed(range: range, target: target, markers: markers)
        case .inlineLatex(let range, let content, let markers):
            return .inlineLatex(range: range, content: content, markers: markers)
        case .ext(let id, let range, let contentRange, let markers, let parsesContent):
            var children: [InlineNode] = []
            if parsesContent, contentRange.length > 0 {
                var inner: [InlineNode] = []
                for node in nodes[openIndex ... closeIndex] {
                    let nodeRange = Self.range(of: node)
                    if case .text = node {
                        let clipped = NSIntersectionRange(nodeRange, contentRange)
                        if clipped.length > 0 { inner.append(.text(clipped)) }
                    } else if nodeRange.location >= contentRange.location, NSMaxRange(nodeRange) <= NSMaxRange(contentRange) {
                        inner.append(node)
                    }
                }
                children = applySpans(tile(inner, region: contentRange), limit: limit)
            }
            return .ext(ExtensionInlineNode(extensionID: id, range: range, contentRange: contentRange,
                                            markers: markers, children: children))
        default:
            return .text(span.fullRange)
        }
    }

    private static func markers(of span: InlineParser.Span) -> [NSRange] {
        switch span {
        case .wikiLink(_, _, _, let markers), .imageEmbed(_, _, let markers), .inlineLatex(_, _, let markers),
             .ext(_, _, _, let markers, _), .link(_, _, _, let markers), .image(_, _, _, let markers):
            return markers
        case .emphasis(_, _, let open, let close):
            return [open, close]
        case .code(let range, _), .escape(let range, _, _):
            return [range]
        }
    }

    static func range(of node: InlineNode) -> NSRange {
        switch node {
        case .text(let range): return range
        case .code(let range, _): return range
        case .emphasis(_, let range, _, _): return range
        case .link(let range, _, _, _, _, _): return range
        case .image(let range, _, _, _): return range
        case .wikiLink(let range, _, _, _): return range
        case .imageEmbed(let range, _, _): return range
        case .inlineLatex(let range, _, _): return range
        case .escape(let range, _, _): return range
        case .ext(let node): return node.range
        }
    }

    private func between(_ markers: [NSRange]) -> NSRange {
        let start = NSMaxRange(markers[0])
        return NSRange(location: start, length: max(0, markers[1].location - start))
    }
}
