import AppKit
import Testing
@testable import MarkdownEngine

@MainActor
@Suite("Link text attributes")
struct LinkTextAttributesTests {

    @Test("a text view that draws links in the theme color gives every link the theme link color")
    func themeLinkColor() {
        let textView = NativeTextView(frame: .zero)
        var configuration = MarkdownEditorConfiguration.default
        configuration.theme.link = .systemPink
        configuration.link.drawsLinksInThemeColor = true
        textView.configuration = configuration
        #expect(textView.linkTextAttributes?[.foregroundColor] as? NSColor == .systemPink)
        #expect(textView.linkTextAttributes?[.underlineStyle] as? Int == NSUnderlineStyle.single.rawValue)
        #expect(textView.linkTextAttributes?[.cursor] as? NSCursor == .pointingHand)
    }

    @Test("a text view left at the default keeps the AppKit link color")
    func defaultLinkColor() {
        let textView = NativeTextView(frame: .zero)
        let before = textView.linkTextAttributes?[.foregroundColor] as? NSColor
        var configuration = MarkdownEditorConfiguration.default
        configuration.theme.link = .systemPink
        textView.configuration = configuration
        #expect(textView.linkTextAttributes?[.foregroundColor] as? NSColor == before)
        #expect(before != .systemPink)
    }

    @Test("a coordinator configuration update recolors the links of its text view")
    func coordinatorUpdate() {
        let textView = NativeTextView(frame: .zero)
        let coordinator = NativeTextViewCoordinator(text: .constant(""), fontName: "SF Pro", fontSize: 16, isWikiLinkActive: .constant(false), onLinkClick: nil, onInlineSelectionChange: nil)
        coordinator.textView = textView
        var configuration = MarkdownEditorConfiguration.default
        configuration.theme.link = .systemTeal
        configuration.link.drawsLinksInThemeColor = true
        coordinator.configuration = configuration
        #expect(textView.linkTextAttributes?[.foregroundColor] as? NSColor == .systemTeal)
    }
}
