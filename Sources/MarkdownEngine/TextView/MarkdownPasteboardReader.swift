#if os(macOS)
import AppKit

@MainActor
enum MarkdownPasteboardReader {
    struct Selection {
        let markdown: String
        let storageForm: Bool
    }

    static func richSelection(from pasteboard: NSPasteboard) -> Selection? {
        let items = pasteboard.pasteboardItems ?? []
        let converted = items.map(selection)
        guard converted.contains(where: { $0 != nil }) else { return nil }
        let selections = zip(items, converted).compactMap { item, rich -> Selection? in
            if let rich { return rich }
            return item.string(forType: .string).map { Selection(markdown: $0, storageForm: false) }
        }
        guard !selections.isEmpty else { return nil }
        return Selection(markdown: selections.map(\.markdown).joined(separator: "\n\n"),
                         storageForm: selections.allSatisfy(\.storageForm))
    }

    private static func selection(from item: NSPasteboardItem) -> Selection? {
        for type in [MarkdownPasteboardWriter.markdownType,
                     NSPasteboard.PasteboardType("net.daringfireball.markdown"),
                     NSPasteboard.PasteboardType("public.markdown")] {
            if let markdown = item.string(forType: type), !markdown.isEmpty {
                return Selection(markdown: markdown, storageForm: type == MarkdownPasteboardWriter.markdownType)
            }
        }
        if item.types.contains(where: { $0.rawValue.lowercased().contains("vscode") }),
           let plain = item.string(forType: .string) {
            return Selection(markdown: plain, storageForm: false)
        }
        if let attributed = AppleNotesPasteboardReader.attributedText(from: item),
           let markdown = AttributedTextToMarkdownConverter.markdown(from: attributed) {
            return Selection(markdown: markdown, storageForm: false)
        }
        if let data = item.data(forType: .html),
           let html = decodeHTML(data),
           let markdown = HTMLToMarkdownConverter.markdown(fromHTML: html) {
            return Selection(markdown: markdown, storageForm: false)
        }
        if let data = item.data(forType: NSPasteboard.PasteboardType("com.apple.webarchive")),
           let archive = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let resource = archive["WebMainResource"] as? [String: Any],
           let htmlData = resource["WebResourceData"] as? Data,
           let html = decodeHTML(htmlData),
           let markdown = HTMLToMarkdownConverter.markdown(fromHTML: html) {
            return Selection(markdown: markdown, storageForm: false)
        }
        for (type, format) in [(NSPasteboard.PasteboardType.rtfd, NSAttributedString.DocumentType.rtfd),
                               (.rtf, .rtf)] {
            if let data = item.data(forType: type),
               let attributed = try? NSAttributedString(data: data, options: [.documentType: format], documentAttributes: nil),
               let markdown = AttributedTextToMarkdownConverter.markdown(from: attributed) {
                return Selection(markdown: markdown, storageForm: false)
            }
        }
        return nil
    }

    private static func decodeHTML(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
    }
}
#endif
