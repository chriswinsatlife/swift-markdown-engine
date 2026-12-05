#if os(macOS)
import AppKit

@MainActor
enum AttributedTextToMarkdownConverter {
    static func markdown(from attributed: NSAttributedString) -> String? {
        guard attributed.length > 0 else { return nil }
        guard let data = try? attributed.data(from: NSRange(location: 0, length: attributed.length),
                                              documentAttributes: [.documentType: NSAttributedString.DocumentType.html,
                                                                   .characterEncoding: String.Encoding.utf8.rawValue]),
              let html = String(data: data, encoding: .utf8),
              let markdown = HTMLToMarkdownConverter.markdown(fromHTML: html)
        else { return attributed.string }
        return markdown
    }
}
#endif
