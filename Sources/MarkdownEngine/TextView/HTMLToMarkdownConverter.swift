import Foundation
enum HTMLToMarkdownConverter {

    static func markdown(fromHTML html: String) -> String? {
        var sawTag = false
        let source = clipboardFragment(html)
        let root = parse(source, sawTag: &sawTag)
        applyStyles(to: root)
        guard sawTag else { return nil }
        let rendered = renderBlocks(root.children).htmlTrimmed
        return rendered.isEmpty ? nil : rendered
    }

    private final class Node {
        let name: String
        var attrs: [String: String]
        var children: [Node] = []
        var text: String

        init(name: String, attrs: [String: String] = [:], text: String = "") {
            self.name = name
            self.attrs = attrs
            self.text = text
        }

        var isText: Bool { name.isEmpty }
    }

    private static func clipboardFragment(_ html: String) -> String {
        var source = html
        if let start = source.range(of: "<!--StartFragment-->", options: .caseInsensitive),
           let end = source.range(of: "<!--EndFragment-->", options: .caseInsensitive),
           start.upperBound <= end.lowerBound {
            let expression = try! NSRegularExpression(pattern: #"<style\b[^>]*>.*?</style>"#, options: [.caseInsensitive, .dotMatchesLineSeparators])
            let nsSource = source as NSString
            let styles = expression.matches(in: source, range: NSRange(location: 0, length: nsSource.length)).map { nsSource.substring(with: $0.range) }.joined()
            return styles + String(source[start.upperBound..<end.lowerBound])
        }
        if source.hasPrefix("Version:"), let start = source.range(of: "<") {
            source = String(source[start.lowerBound...])
        }
        return source
    }

    private static let voidElements: Set<String> = [
        "br", "hr", "img", "input", "meta", "link", "source", "col", "area", "base", "wbr", "embed", "param", "track"
    ]

    private static func parse(_ html: String, sawTag: inout Bool) -> Node {
        let root = Node(name: "#root")
        var stack = [root]
        let chars = Array(html)
        let n = chars.count
        var i = 0

        func top() -> Node { stack[stack.count - 1] }
        func appendText(_ s: String) {
            if !s.isEmpty { top().children.append(Node(name: "", text: s)) }
        }

        while i < n {
            if chars[i] == "<" {
                if hasPrefix(chars, at: i, "<!--") {
                    var j = i + 4
                    while j + 2 < n, !(chars[j] == "-" && chars[j + 1] == "-" && chars[j + 2] == ">") {
                        j += 1
                    }
                    i = (j + 2 < n) ? j + 3 : n
                    continue
                }
                if i + 1 < n, chars[i + 1] == "!" || chars[i + 1] == "?" {
                    var j = i + 1
                    while j < n, chars[j] != ">" { j += 1 }
                    i = (j < n) ? j + 1 : n
                    continue
                }
                var j = i + 1
                var quote: Character?
                while j < n {
                    let character = chars[j]
                    if let active = quote {
                        if character == active { quote = nil }
                    } else if character == "\"" || character == "'" {
                        quote = character
                    } else if character == ">" { break }
                    j += 1
                }
                if j >= n {
                    appendText(decodeHTMLEntities(String(chars[i..<n])))
                    break
                }
                let inner = String(chars[(i + 1)..<j])
                i = j + 1
                sawTag = true

                if inner.hasPrefix("/") {
                    let name = tagName(String(inner.dropFirst()))
                    if let idx = stack.lastIndex(where: { $0.name == name }), idx >= 1 {
                        stack.removeSubrange(idx...)
                    }
                } else {
                    let selfClose = inner.hasSuffix("/")
                    let body = selfClose ? String(inner.dropLast()) : inner
                    let name = tagName(body)
                    guard name.first?.isLetter == true else {
                        appendText("<" + inner + ">")
                        continue
                    }
                    if ["li", "p", "tr", "td", "th"].contains(name),
                       let index = stack.lastIndex(where: { $0.name == name }), index > 0 {
                        let boundaries: Set<String> = name == "li" ? ["ul", "ol"] : name == "p" ? ["li", "td", "th", "div"] : name == "tr" ? ["table"] : ["tr", "table"]
                        if !stack[(index + 1)...].contains(where: { boundaries.contains($0.name) }) { stack.removeSubrange(index...) }
                    }
                    let node = Node(name: name, attrs: parseAttrs(body, name: name))
                    top().children.append(node)
                    if !selfClose && !voidElements.contains(name) {
                        stack.append(node)
                    }
                }
            } else {
                var j = i
                while j < n, chars[j] != "<" { j += 1 }
                appendText(decodeHTMLEntities(String(chars[i..<j])))
                i = j
            }
        }
        return root
    }

    private static func hasPrefix(_ chars: [Character], at i: Int, _ prefix: String) -> Bool {
        let p = Array(prefix)
        guard i + p.count <= chars.count else { return false }
        for k in 0..<p.count where chars[i + k] != p[k] { return false }
        return true
    }
    private static func tagName(_ body: String) -> String {
        var name = ""
        for ch in body {
            if ch.isWhitespace || ch == "/" { break }
            name.append(ch)
        }
        return name.lowercased()
    }

    private static let attrRegex = try! NSRegularExpression(
        pattern: #"([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*(?:=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?"#
    )

    private static func parseAttrs(_ body: String, name: String) -> [String: String] {
        let rest = String(body.dropFirst(name.count))
        guard !rest.isEmpty else { return [:] }
        let ns = rest as NSString
        var attrs: [String: String] = [:]
        for m in attrRegex.matches(in: rest, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: m.range(at: 1)).lowercased()
            var value = ""
            for group in 2...4 where m.range(at: group).location != NSNotFound {
                value = ns.substring(with: m.range(at: group))
                break
            }
            attrs[key] = decodeHTMLEntities(value, inAttribute: true)
        }
        return attrs
    }

    private static func applyStyles(to root: Node) {
        let css = descendants(root, named: "style").map(rawText).joined(separator: "\n")
        let expression = try! NSRegularExpression(pattern: #"([^{}]+)\{([^{}]*)\}"#)
        let nsCSS = css as NSString
        let rules = expression.matches(in: css, range: NSRange(location: 0, length: nsCSS.length)).flatMap { match in
            nsCSS.substring(with: match.range(at: 1)).split(separator: ",").map {
                (String($0).htmlTrimmed, declarations(nsCSS.substring(with: match.range(at: 2))))
            }
        }
        func matches(_ selector: String, _ node: Node) -> Bool {
            guard !selector.contains(where: { $0.isWhitespace || ">+~[:".contains($0) }) else { return false }
            let components = selector.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            let tagAndID = components[0].split(separator: "#", omittingEmptySubsequences: false).map(String.init)
            if !tagAndID[0].isEmpty, tagAndID[0] != "*", tagAndID[0].lowercased() != node.name { return false }
            if tagAndID.count > 1, tagAndID[1] != node.attrs["id"] { return false }
            let classes = Set((node.attrs["class"] ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
            return components.dropFirst().allSatisfy { classes.contains($0) }
        }
        func visit(_ node: Node) {
            var properties: [String: String] = [:]
            for (selector, values) in rules where matches(selector, node) { properties.merge(values) { _, new in new } }
            properties.merge(declarations(node.attrs["style"] ?? "")) { _, new in new }
            for (key, value) in properties { node.attrs["css-" + key] = value }
            for child in node.children { visit(child) }
        }
        visit(root)
    }

    private static func declarations(_ css: String) -> [String: String] {
        var result: [String: String] = [:]
        for declaration in css.split(separator: ";") {
            let parts = declaration.split(separator: ":", maxSplits: 1)
            if parts.count == 2 { result[String(parts[0]).htmlTrimmed.lowercased()] = String(parts[1]).htmlTrimmed.lowercased() }
        }
        return result
    }

    private static func renderBlocks(_ children: [Node]) -> String {
        var blocks: [String] = []
        var inlineBuffer = ""
        var looseItems: [String] = []

        func flushInline() {
            let trimmed = inlineBuffer.htmlTrimmed
            if !trimmed.isEmpty { blocks.append(trimmed) }
            inlineBuffer = ""
        }
        func flushItems() {
            if !looseItems.isEmpty {
                blocks.append(looseItems.joined(separator: "\n"))
                looseItems = []
            }
        }

        for child in children {
            if child.isText {
                if !looseItems.isEmpty,
                   child.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue
                }
                flushItems()
                inlineBuffer += renderInlineNode(child)
                continue
            }
            if child.name == "li" {
                flushInline()
                looseItems.append(renderListItem(child, ordered: false, number: 1, depth: 0))
                continue
            }
            flushItems()
            if let block = renderBlock(child) {
                flushInline()
                if !block.isEmpty { blocks.append(block) }
            } else {
                inlineBuffer += renderInlineNode(child)
            }
        }
        flushInline()
        flushItems()
        return blocks.joined(separator: "\n\n")
    }
    private static func renderBlock(_ node: Node) -> String? {
        if isHidden(node) { return "" }
        switch node.name {
        case "h1", "h2", "h3", "h4", "h5", "h6":
            let level = Int(node.name.dropFirst()) ?? 1
            return String(repeating: "#", count: level) + " "
                + renderInlineChildren(node.children).htmlTrimmed
        case "p":
            return renderInlineNode(node).htmlTrimmed
        case "hr":
            return "----"
        case "ul":
            return renderList(node, ordered: false, depth: 0)
        case "ol":
            return renderList(node, ordered: true, depth: 0)
        case "blockquote":
            let inner = renderBlocks(node.children)
            let lines = inner.components(separatedBy: "\n").map { $0.isEmpty ? ">" : "> " + $0 }
            return lines.joined(separator: "\n")
        case "pre":
            return renderPre(node)
        case "table":
            return renderTable(node)
        case "div":
            return renderBlocks(node.children)
        case "html", "body":
            return renderBlocks(node.children)
        case "head", "style", "script", "title":
            return ""
        default:
            return containsBlock(node) ? renderBlocks(node.children) : nil
        }
    }
    private static let blockElements: Set<String> = [
        "p", "ul", "ol", "li", "h1", "h2", "h3", "h4", "h5", "h6",
        "table", "blockquote", "pre", "hr"
    ]
    private static func containsBlock(_ node: Node) -> Bool {
        node.children.contains { blockElements.contains($0.name) || containsBlock($0) }
    }

    private static func renderList(_ node: Node, ordered: Bool, depth: Int) -> String {
        var items: [String] = []
        var number = 0
        if ordered, let start = node.attrs["start"], let seed = Int(start) {
            number = seed - 1
        }
        for child in node.children {
            switch child.name {
            case "li":
                number += 1
                items.append(renderListItem(child, ordered: ordered, number: number, depth: depth))
            case "ul", "ol":
                let sub = renderList(child, ordered: child.name == "ol", depth: depth + 1)
                if !sub.isEmpty { items.append(sub) }
            default:
                continue
            }
        }
        return items.joined(separator: "\n")
    }

    private static func renderListItem(_ li: Node, ordered: Bool, number: Int, depth: Int) -> String {
        let indent = String(repeating: "\t", count: depth)

        var marker: String
        if let box = findCheckbox(li) {
            marker = isChecked(box) ? "- [x] " : "- [ ] "
        } else {
            marker = ordered ? "\(number). " : "- "
        }
        var head = ""
        var headSet = false
        var blocks: [String] = []
        var nestedLists: [String] = []
        var inlineRun: [Node] = []

        func flushInline() {
            guard !inlineRun.isEmpty else { return }
            let rendered = renderInlineChildren(inlineRun).htmlTrimmed
            inlineRun.removeAll()
            guard !rendered.isEmpty else { return }
            if !headSet { head = rendered; headSet = true } else { blocks.append(rendered) }
        }

        func walk(_ children: [Node]) {
            for child in children {
                switch child.name {
                case "ul", "ol":
                    flushInline()
                    let sub = renderList(child, ordered: child.name == "ol", depth: depth + 1)
                    if !sub.isEmpty { nestedLists.append(sub) }
                case "div":
                    walk(child.children)
                case "p", "blockquote", "pre", "table", "hr",
                     "h1", "h2", "h3", "h4", "h5", "h6":
                    flushInline()
                    if let block = renderBlock(child), !block.isEmpty { blocks.append(block) }
                default:
                    if containsBlock(child) { walk(child.children) } else { inlineRun.append(child) }
                }
            }
        }
        walk(li.children)
        flushInline()
        if !headSet, !blocks.isEmpty {
            head = blocks.removeFirst()
            headSet = true
        }
        if findCheckbox(li) == nil, !ordered {
            if head.hasPrefix("\\[ \\] ") {
                marker = "- [ ] "
                head = String(head.dropFirst(6))
            } else if head.hasPrefix("\\[x\\] ") || head.hasPrefix("\\[X\\] ") {
                marker = "- [x] "
                head = String(head.dropFirst(6))
            }
        }
        let contIndent = indent + String(repeating: " ", count: marker.count)
        let headLines = head.components(separatedBy: "\n")
        var line = indent + marker + (headLines.first ?? "")
        for extra in headLines.dropFirst() {
            line += "\n" + (extra.isEmpty ? "" : contIndent + extra)
        }
        for block in blocks {
            line += "\n\n" + indentLines(block, by: contIndent)
        }
        for nested in nestedLists {
            line += "\n" + nested
        }
        return line
    }

    private static func indentLines(_ s: String, by prefix: String) -> String {
        s.components(separatedBy: "\n")
            .map { $0.isEmpty ? "" : prefix + $0 }
            .joined(separator: "\n")
    }

    private static func renderPre(_ node: Node) -> String {
        let source = firstDescendant(node, named: "code") ?? node
        var language = ""
        if let cls = source.attrs["class"] {
            for token in cls.split(separator: " ") where token.hasPrefix("language-") {
                language = String(token.dropFirst("language-".count))
                break
            }
        }
        var code = rawText(source)
        if code.hasPrefix("\n") { code.removeFirst() }
        if code.hasSuffix("\n") { code.removeLast() }
        let fence = String(repeating: "`", count: max(3, longestBacktickRun(code) + 1))
        return "\(fence)\(language)\n\(code)\n\(fence)"
    }

    private static func renderTable(_ node: Node) -> String {
        let trs = descendants(node, named: "tr")
        var rows: [[String]] = []
        for tr in trs {
            var cells: [String] = []
            for cell in tr.children where cell.name == "td" || cell.name == "th" {
                let text = renderInlineChildren(cell.children).htmlTrimmed
                    .replacingOccurrences(of: "|", with: #"\|"#)
                    .replacingOccurrences(of: "\n", with: " ")
                cells.append(text)
            }
            if !cells.isEmpty { rows.append(cells) }
        }
        guard !rows.isEmpty else { return "" }

        let columns = rows.map(\.count).max() ?? 0
        guard columns > 0 else { return "" }
        func pad(_ row: [String]) -> [String] {
            row + Array(repeating: "", count: max(0, columns - row.count))
        }

        var lines: [String] = []
        lines.append("| " + pad(rows[0]).joined(separator: " | ") + " |")
        lines.append("|" + Array(repeating: "---", count: columns).joined(separator: "|") + "|")
        for row in rows.dropFirst() {
            lines.append("| " + pad(row).joined(separator: " | ") + " |")
        }
        return lines.joined(separator: "\n")
    }

    private struct InlineRun {
        var text: String
        let formats: Set<String>
        let destination: String?
        let code: Bool
        let literal: Bool
    }

    private static func renderInlineChildren(_ children: [Node]) -> String {
        var runs: [InlineRun] = []
        for child in children { collectInlineRuns(child, formats: [], destination: nil, code: false, into: &runs) }
        var groups: [[InlineRun]] = []
        for run in runs {
            if let group = groups.last, group.last?.destination == run.destination {
                groups[groups.count - 1].append(run)
            } else { groups.append([run]) }
        }
        return groups.map { group in
            let text = renderFormats(group, levels: ["bold", "italic", "strike", "underline", "highlight"])
            guard let destination = group.first?.destination, !text.htmlTrimmed.isEmpty else { return text }
            return "[\(text)](\(formatLinkDestination(destination)))"
        }.joined()
    }

    private static func renderInlineNode(_ node: Node) -> String {
        renderInlineChildren([node])
    }

    private static func isHidden(_ node: Node) -> Bool {
        node.attrs["hidden"] != nil || node.attrs["css-display"] == "none" || node.attrs["css-visibility"] == "hidden"
    }

    private static func collectInlineRuns(_ node: Node, formats inherited: Set<String>, destination inheritedDestination: String?, code inheritedCode: Bool, into runs: inout [InlineRun]) {
        if node.isText {
            let text = inheritedCode ? node.text : collapseWhitespace(node.text)
            if !text.isEmpty { runs.append(InlineRun(text: text, formats: inherited, destination: inheritedDestination, code: inheritedCode, literal: false)) }
            return
        }
        if isHidden(node) || ["head", "style", "script", "title", "input"].contains(node.name) { return }
        let destination = node.name == "a" ? node.attrs["href"].flatMap { $0.isEmpty ? nil : $0 } : inheritedDestination
        var formats = inherited
        if ["b", "strong"].contains(node.name) { formats.insert("bold") }
        if ["i", "em"].contains(node.name) { formats.insert("italic") }
        if ["s", "del", "strike"].contains(node.name) { formats.insert("strike") }
        if node.name == "u" { formats.insert("underline") }
        if node.name == "mark" { formats.insert("highlight") }
        if let weight = node.attrs["css-font-weight"] {
            if weight == "bold" || weight == "bolder" || (Int(weight) ?? 0) >= 600 { formats.insert("bold") }
            else if weight == "normal" || (Int(weight).map { $0 < 600 } ?? false) { formats.remove("bold") }
        }
        if let style = node.attrs["css-font-style"] {
            if style == "italic" || style == "oblique" { formats.insert("italic") }
            else if style == "normal" { formats.remove("italic") }
        }
        let decoration = node.attrs["css-text-decoration"] ?? node.attrs["css-text-decoration-line"] ?? ""
        if decoration.contains("line-through") { formats.insert("strike") }
        if decoration.contains("underline"), destination == nil { formats.insert("underline") }
        let font = node.attrs["css-font-family"] ?? node.attrs["css-font"] ?? ""
        let code = node.name == "code" || inheritedCode || font.contains("monospace") || font.contains("menlo") || font.contains("courier")
        if node.name == "br" {
            runs.append(InlineRun(text: "  \n", formats: [], destination: nil, code: false, literal: true))
            return
        }
        if node.name == "img" {
            let alt = escapeMarkdown(node.attrs["alt"] ?? "")
            let text = node.attrs["src"].map { "![\(alt)](\(formatLinkDestination($0)))" } ?? alt
            runs.append(InlineRun(text: text, formats: formats, destination: destination, code: false, literal: true))
            return
        }
        for child in node.children { collectInlineRuns(child, formats: formats, destination: destination, code: code, into: &runs) }
    }

    private static func renderFormats(_ runs: [InlineRun], levels: [String]) -> String {
        guard let level = levels.first else {
            var merged: [InlineRun] = []
            for run in runs {
                if let last = merged.last, last.code == run.code, last.literal == run.literal {
                    merged[merged.count - 1].text += run.text
                } else { merged.append(run) }
            }
            return merged.map { $0.literal ? $0.text : $0.code ? codeSpan($0.text) : escapeMarkdown($0.text) }.joined()
        }
        var groups: [[InlineRun]] = []
        for run in runs {
            if let group = groups.last, group.last?.formats.contains(level) == run.formats.contains(level) {
                groups[groups.count - 1].append(run)
            } else { groups.append([run]) }
        }
        let delimiter = ["bold": "**", "italic": "*", "strike": "~~", "underline": "~", "highlight": "=="][level]!
        return groups.map { group in
            let text = renderFormats(group, levels: Array(levels.dropFirst()))
            return group.first?.formats.contains(level) == true ? wrap(text, delimiter: delimiter) : text
        }.joined()
    }

    private static func wrap(_ text: String, delimiter: String) -> String {
        let core = text.htmlTrimmed
        guard !core.isEmpty else { return text }
        let leading = String(text.prefix(while: \.isWhitespace))
        let trailing = String(text.reversed().prefix(while: \.isWhitespace).reversed())
        return leading + delimiter + core + delimiter + trailing
    }

    private static func longestBacktickRun(_ text: String) -> Int {
        var longest = 0
        var current = 0
        for character in text {
            current = character == "`" ? current + 1 : 0
            longest = max(longest, current)
        }
        return longest
    }

    private static func codeSpan(_ text: String) -> String {
        let content = text.replacingOccurrences(of: "\n", with: " ")
        let delimiter = String(repeating: "`", count: longestBacktickRun(content) + 1)
        let padding = content.hasPrefix("`") || content.hasSuffix("`") || (content.hasPrefix(" ") && content.hasSuffix(" ") && !content.allSatisfy(\.isWhitespace)) ? " " : ""
        return delimiter + padding + content + padding + delimiter
    }

    private static func escapeMarkdown(_ s: String) -> String {
        guard !s.isEmpty else { return s }
        let chars = Array(s)
        var out = ""
        var i = 0
        if chars[0] == "#" {
            var hashes = 0
            while hashes < chars.count, hashes < 6, chars[hashes] == "#" { hashes += 1 }
            if hashes < chars.count, chars[hashes] == " " {
                out.append("\\#")
                i = 1
            }
        } else if chars[0] == ">" {
            out.append("\\>")
            i = 1
        } else if chars[0] == "-" || chars[0] == "*" || chars[0] == "+" {
            if chars.count > 1, chars[1] == " " {
                out.append("\\")
                out.append(chars[0])
                i = 1
            }
        } else if chars[0].isNumber {
            var d = 0
            while d < chars.count, chars[d].isNumber { d += 1 }
            if d < chars.count, chars[d] == "." || chars[d] == ")",
               d + 1 == chars.count || chars[d + 1] == " " {
                for k in 0..<d { out.append(chars[k]) }
                out.append("\\")
                out.append(chars[d])
                i = d + 1
            }
        }
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "\\", "*", "_", "`", "[", "]", "<", "~":
                out.append("\\")
                out.append(c)
            default:
                out.append(c)
            }
            i += 1
        }
        return out
    }
    private static func formatLinkDestination(_ href: String) -> String {
        let hasWhitespace = href.contains { $0.isWhitespace }
        var depth = 0
        var balanced = true
        for c in href {
            if c == "(" {
                depth += 1
            } else if c == ")" {
                depth -= 1
                if depth < 0 { balanced = false; break }
            }
        }
        if depth != 0 { balanced = false }
        guard hasWhitespace || !balanced else { return href }
        let safe = href
            .replacingOccurrences(of: "<", with: "%3C")
            .replacingOccurrences(of: ">", with: "%3E")
        return "<\(safe)>"
    }

    private static func findCheckbox(_ node: Node) -> Node? {
        for child in node.children {
            if ["ul", "ol"].contains(child.name) { continue }
            if child.name == "input", child.attrs["type"]?.lowercased() == "checkbox" {
                return child
            }
            if let found = findCheckbox(child) { return found }
        }
        return nil
    }

    private static func isChecked(_ input: Node) -> Bool {
        guard let value = input.attrs["checked"] else { return false }
        return value.isEmpty || value.lowercased() == "checked" || value.lowercased() == "true"
    }

    private static func firstDescendant(_ node: Node, named name: String) -> Node? {
        for child in node.children {
            if child.name == name { return child }
            if let found = firstDescendant(child, named: name) { return found }
        }
        return nil
    }

    private static func descendants(_ node: Node, named name: String) -> [Node] {
        var result: [Node] = []
        for child in node.children {
            if child.name == name { result.append(child) }
            result.append(contentsOf: descendants(child, named: name))
        }
        return result
    }
    private static func rawText(_ node: Node) -> String {
        if node.isText { return node.text }
        return node.children.map(rawText).joined()
    }
    private static func collapseWhitespace(_ s: String) -> String {
        var out = ""
        var pendingSpace = false
        for ch in s {
            if ch.isWhitespace {
                pendingSpace = true
                continue
            }
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
            out.append(ch)
        }
        if pendingSpace { out.append(" ") }
        return out
    }

    private static func decodeHTMLEntities(_ text: String, inAttribute: Bool = false) -> String {
        guard text.contains("&") else { return text }
        let input = Array(text)
        var result = ""
        var position = 0
        while position < input.count {
            guard input[position] == "&" else {
                result.append(input[position])
                position += 1
                continue
            }
            var end = position + 1
            if end < input.count, input[end] == "#" {
                end += 1
                let hexadecimal = end < input.count && (input[end] == "x" || input[end] == "X")
                if hexadecimal { end += 1 }
                let firstDigit = end
                while end < input.count, input[end].isASCII,
                      hexadecimal ? input[end].isHexDigit : input[end].isNumber { end += 1 }
                if end > firstDigit {
                    let number = UInt32(String(input[firstDigit..<end]), radix: hexadecimal ? 16 : 10) ?? 0xFFFD
                    result.unicodeScalars.append(numericReference(number))
                    position = end < input.count && input[end] == ";" ? end + 1 : end
                    continue
                }
            } else {
                while end < input.count, end - position <= 32, input[end].isASCII,
                      input[end].isLetter || input[end].isNumber { end += 1 }
                if end < input.count, input[end] == ";" { end += 1 }
                var matched = false
                while end > position + 1 {
                    let name = String(input[(position + 1)..<end])
                    if let replacement = HTMLNamedCharacterReferences.values[name] {
                        let ambiguous = !name.hasSuffix(";") && end < input.count
                            && (input[end].isLetter || input[end].isNumber || input[end] == "=")
                        if !inAttribute || !ambiguous {
                            result += replacement
                            position = end
                            matched = true
                            break
                        }
                    }
                    end -= 1
                }
                if matched { continue }
            }
            result.append("&")
            position += 1
        }
        return result
    }

    private static func numericReference(_ value: UInt32) -> Unicode.Scalar {
        let replacements: [UInt32: UInt32] = [
            0x80: 0x20AC, 0x82: 0x201A, 0x83: 0x0192, 0x84: 0x201E, 0x85: 0x2026,
            0x86: 0x2020, 0x87: 0x2021, 0x88: 0x02C6, 0x89: 0x2030, 0x8A: 0x0160,
            0x8B: 0x2039, 0x8C: 0x0152, 0x8E: 0x017D, 0x91: 0x2018, 0x92: 0x2019,
            0x93: 0x201C, 0x94: 0x201D, 0x95: 0x2022, 0x96: 0x2013, 0x97: 0x2014,
            0x98: 0x02DC, 0x99: 0x2122, 0x9A: 0x0161, 0x9B: 0x203A, 0x9C: 0x0153,
            0x9E: 0x017E, 0x9F: 0x0178
        ]
        return Unicode.Scalar(replacements[value] ?? (value == 0 ? 0xFFFD : value)) ?? "\u{FFFD}"
    }

}

private extension String {
    var htmlTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
