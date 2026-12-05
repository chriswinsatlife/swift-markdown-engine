#if os(macOS)
import AppKit

extension NativeTextView {
    private static let pastableTextExtensions: Set<String> = [
        "md", "markdown", "mdown", "mkd", "txt", "text"
    ]

    override func paste(_ sender: Any?) {
        guard isEditable else {
            super.paste(sender)
            return
        }

        paste(from: .general, sender: sender)
    }

    func paste(from pasteboard: NSPasteboard, sender: Any? = nil) {
        guard isEditable else { return }
        if let selection = MarkdownPasteboardReader.richSelection(from: pasteboard) {
            insertPreservingBlockquote(selection.markdown, storageForm: selection.storageForm)
            return
        }

        if let imageEmbed = onPasteImage?(pasteboard), !imageEmbed.isEmpty {
            insertBlockEmbed(imageEmbed)
            return
        }

        if let pasted = pasteboard.string(forType: .string) {
            if !pasted.isEmpty {
                insertPreservingBlockquote(pasted)
                return
            }
        }

        if let fileText = textFromPastedFileURL(pasteboard: pasteboard) {
            if !fileText.isEmpty {
                insertPreservingBlockquote(fileText)
                return
            }
        }

        pasteAsPlainText(sender)
    }
    private func insertPasted(_ text: String, replacementRange: NSRange) {
        breakUndoCoalescing()
        insertText(text, replacementRange: replacementRange)
        undoManager?.setActionName("Paste")
        breakUndoCoalescing()
    }
    private func insertPreservingBlockquote(_ text: String, storageForm: Bool = false) {
        let sel = selectedRange()
        var prepared = MarkdownLists.blockquoteContinuedPaste(text, at: sel.location, in: string)
        if endsInTableRow(prepared) { prepared += "\n" }
        if storageForm, prepared.contains("[["),
           let inserted = insertStorageMarkdown(prepared, replacing: sel, actionName: "Paste") {
            setSelectedRange(NSRange(location: NSMaxRange(inserted), length: 0))
            scrollRangeToVisible(selectedRange())
            return
        }
        insertPasted(prepared, replacementRange: sel)
    }
    private func endsInTableRow(_ text: String) -> Bool {
        guard !text.hasSuffix("\n"),
              let lastLine = text.split(separator: "\n", omittingEmptySubsequences: false).last
        else { return false }
        let t = lastLine.trimmingCharacters(in: .whitespaces)
        return t.count >= 3 && t.hasPrefix("|") && t.hasSuffix("|")
    }
    func insertBlockEmbed(_ embed: String, actionName: String = "Paste") {
        let sel = selectedRange()
        let nsText = string as NSString
        var prefix = ""
        var suffix = ""
        if sel.location > 0, nsText.character(at: sel.location - 1) != 0x0A {
            prefix = "\n"
        }
        let afterLocation = sel.location + sel.length
        if afterLocation < nsText.length, nsText.character(at: afterLocation) != 0x0A {
            suffix = "\n"
        }
        guard let inserted = insertStorageMarkdown(prefix + embed + suffix, replacing: sel,
                                                   actionName: actionName) else { return }
        setSelectedRange(NSRange(location: NSMaxRange(inserted), length: 0))
        scrollRangeToVisible(selectedRange())
    }
    @discardableResult
    func insertStorageMarkdown(_ storage: String, replacing range: NSRange, actionName: String) -> NSRange? {
        let raw = configuration.rawSourceMode
        let state = WikiLinkService.makeDisplayState(from: storage)
        let text = raw ? storage : state.display
        let display = text as NSString

        let coordinator = delegate as? NativeTextViewCoordinator
        breakUndoCoalescing()
        coordinator?.isProgrammaticEdit = true
        defer { coordinator?.isProgrammaticEdit = false }
        guard shouldChangeText(in: range, replacementString: text) else { return nil }
        textStorage?.replaceCharacters(in: range, with: text)
        for (key, link) in raw ? [:] : state.metadata {
            guard let id = link.id, !id.isEmpty else { continue }
            let open = display.character(at: key.location) == 0x21 ? 3 : 2
            let length = key.length - open - 2
            guard length > 0 else { continue }
            textStorage?.addAttribute(.wikiLinkID, value: id,
                                      range: NSRange(location: range.location + key.location + open, length: length))
        }
        didChangeText()
        undoManager?.setActionName(actionName)
        breakUndoCoalescing()
        return NSRange(location: range.location, length: display.length)
    }
    func storageMarkdown(in range: NSRange) -> String {
        guard let ts = textStorage, range.length > 0, NSMaxRange(range) <= ts.length else { return "" }
        let piece = ts.attributedSubstring(from: range)
        guard !configuration.rawSourceMode else { return piece.string }
        return WikiLinkService.makeStorageState(from: piece.string, existingMetadata: [:],
                                                textStorage: NSTextStorage(attributedString: piece)).storage
    }
    private func textFromPastedFileURL(pasteboard: NSPasteboard) -> String? {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
        for url in urls where url.isFileURL {
            guard Self.pastableTextExtensions.contains(url.pathExtension.lowercased()) else { continue }
            if let s = try? String(contentsOf: url, encoding: .utf8) { return s }
            if let s = try? String(contentsOf: url) { return s }
        }
        return nil
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if let undoState = validateUndoItem(item) { return undoState }
        if item.action == #selector(paste(_:)) {
            let pasteboard = NSPasteboard.general
            if MarkdownPasteboardReader.richSelection(from: pasteboard) != nil { return true }
            if PasteboardImageReader.canPasteImage(from: pasteboard) { return true }
            if textFromPastedFileURL(pasteboard: pasteboard) != nil { return true }
        }
        return super.validateUserInterfaceItem(item)
    }
    static func htmlHasBlockStructure(_ html: String) -> Bool {
        let blockTags = ["ul", "ol", "li", "h1", "h2", "h3", "h4", "h5", "h6",
                         "table", "blockquote", "pre", "hr"]
        for tag in blockTags where openingTagCount(html, tag, stopAfter: 1) > 0 {
            return true
        }
        let inlineTags = ["strong", "em", "b", "i", "code", "mark", "del", "s", "a", "u"]
        if openingTagCount(html, "p", stopAfter: 2) >= 2,
           inlineTags.contains(where: { openingTagCount(html, $0, stopAfter: 1) > 0 }) {
            return true
        }
        return false
    }
    private static func openingTagCount(_ html: String, _ tag: String, stopAfter: Int) -> Int {
        let needle = "<" + tag
        var count = 0
        var searchRange = html.startIndex..<html.endIndex
        while let r = html.range(of: needle, options: .caseInsensitive, range: searchRange) {
            if r.upperBound < html.endIndex {
                let c = html[r.upperBound]
                if c == ">" || c == "/" || c == " " || c == "\t" || c == "\n" || c == "\r" {
                    count += 1
                    if count >= stopAfter { return count }
                }
            }
            searchRange = r.upperBound..<html.endIndex
        }
        return count
    }
}
#endif
