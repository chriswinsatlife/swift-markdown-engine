//
//  MarkdownStyler+OrderedMarkers.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 30.07.26.
//
//  Membership helper for `1.` / `1)` ordered markers. The number the editor
//  SHOWS is positional (`MarkdownASTStyler`) and is painted over the source
//  digits; a SELECTION sweeping the marker reverts it to those digits, so the
//  coordinator has to recognise the lines that can do it. The caret does not:
//  it leaves the painted number standing. Rendering itself lives in the AST
//  styler; this file only answers membership.
//

#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import Foundation

extension MarkdownStyler {

    /// Indented ordered marker at line start, excluding task items — the AST
    /// styler never overlays those, so their digits are always literal.
    static let orderedListRegex: NSRegularExpression = try! NSRegularExpression(
        pattern: #"^([ \t]*)(\d+[.)])([ \t]+)(?!\[[ xX]\])"#,
        options: [.anchorsMatchLines]
    )

    static func hasOrderedListLine(_ text: String, in range: NSRange) -> Bool {
        let ns = text as NSString
        guard range.location >= 0, range.length > 0, NSMaxRange(range) <= ns.length else {
            return orderedListRegex.firstMatch(in: text, options: [], range: range) != nil
        }
        var units = [unichar](repeating: 0, count: range.length)
        ns.getCharacters(&units, range: range)
        var lineStart = true
        var candidate = false
        for unit in units {
            if lineStart {
                if unit == 0x20 || unit == 0x09 { continue }
                if (0x30 ... 0x39).contains(unit) || unit >= 0x80 {
                    candidate = true
                    break
                }
                lineStart = false
            }
            if (0x0A ... 0x0D).contains(unit) || unit == 0x85 || unit == 0x2028 || unit == 0x2029 { lineStart = true }
        }
        guard candidate else { return false }
        return orderedListRegex.firstMatch(in: text, options: [], range: range) != nil
    }
}
