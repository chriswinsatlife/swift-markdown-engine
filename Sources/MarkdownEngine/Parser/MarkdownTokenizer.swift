//
//  MarkdownTokenizer.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 18.02.26.
//

// The token namespace. Tokens are produced by `parseTokensViaAST`
// (`BlockScopedTokenizer`): block structure + block-level tokens come from
// `BlockParser` + `BlockLevelTokenizer` (hand scanners, no regex), inline
// tokens from the AST (`InlineParser` → `InlineASTAdapter`). This file keeps
// only the code-block language helper.
import Foundation

// MARK: - Tokenizer
enum MarkdownTokenizer {

    // MARK: - Code Block Helpers

    static func extractLanguage(from token: MarkdownToken, in text: String) -> String? {
        guard token.kind == .codeBlock,
              let openingMarker = token.markerRanges.first else { return nil }

        let nsText = text as NSString
        guard openingMarker.location >= 0, NSMaxRange(openingMarker) <= nsText.length, openingMarker.length > 0 else { return nil }
        let fenceUnit = nsText.character(at: openingMarker.location)
        var infoStart = openingMarker.location
        while infoStart < NSMaxRange(openingMarker), nsText.character(at: infoStart) == fenceUnit { infoStart += 1 }
        let langString = nsText.substring(with: NSRange(location: infoStart, length: NSMaxRange(openingMarker) - infoStart))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return langString.isEmpty ? nil : langString
    }
}
