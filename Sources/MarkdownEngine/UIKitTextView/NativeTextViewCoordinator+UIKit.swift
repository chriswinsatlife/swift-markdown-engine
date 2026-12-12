#if os(iOS)
import SwiftUI
import UIKit

public final class NativeTextViewCoordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
    struct ParsedDocument {
        let tokens: [MarkdownToken]
        let blocks: [Block]
        let codeTokens: [MarkdownToken]
        let blockLatexTokens: [MarkdownToken]
        let imageEmbedTokens: [MarkdownToken]
        let tableTokens: [MarkdownToken]
        let classified: MarkdownStyler.ClassifiedStyleTokens
        let version: Int
    }

    private static let listStructurePrefixRegex = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:(?:\d+[.)])|[-•*+])(?:[ \t]+\[[ xX]\])?[ \t]+"#
    )

    var parent: NativeTextViewWrapper
    var configuration: MarkdownEditorConfiguration = .default
    var fontName = ""
    var fontSize: CGFloat = 0
    var documentId: String?
    var cachedExtensionRegistry: ExtensionRegistry = .empty

    var isProgrammaticEdit = false
    var pendingEditCount = 0
    var pendingEditedRange: NSRange?
    var pendingPreEditActiveTokenIndices: Set<Int>?
    var pendingListStructureEdit = false
    var pendingExtFenceTouched = false
    var pendingFenceRunWindow: (location: Int, oldLength: Int, oldCount: Int)?
    var isRebuildingDocument = false

    var lastSyncedText = ""
    var lastComputedStorage = ""
    var wikiLinkMetadata: [WikiLinkService.RangeKey: WikiLinkService.LinkMetadata] = [:]
    var previousDisplayLength = -1
    var previousFenceRunCount = 0
    var frontMatterRange: NSRange?
    var previousStructureBlocks: [Block] = []

    let parseState = DocumentParseState()
    var parseGeneration = 0
    var parsedDocumentVersion = 0
    private var cachedParsedDocument: ParsedDocument?
    private var cachedParsedText: String?
    private var cachedParsedLength = -1
    private var cachedParseGeneration = -1
    private var activeTokenMemo: (version: Int, selection: NSRange, suppressed: Bool, result: Set<Int>)?

    var activeTokenIndices: Set<Int> = []
    var previousActiveTokenIndices: Set<Int> = []
    var previousCaretLocation: Int?
    var previousSelectedRange: NSRange?

    private var lastFocusRequest: Bool?
    weak var host: NativeTextViewHost?

    init(parent: NativeTextViewWrapper) {
        self.parent = parent
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(handleAutoLinkRefinement(_:)), name: MarkdownASTStyler.autoLinkMatchesDidRefine, object: nil)
    }

    @objc func handleAutoLinkRefinement(_ notification: Notification) {
        guard let textView = host?.textView, !configuration.rawSourceMode, !isRebuildingDocument,
              let paragraph = notification.userInfo?[MarkdownASTStyler.refinedParagraphUserInfoKey] as? String else { return }
        let paragraphs = MarkdownASTStyler.ranges(ofParagraph: paragraph, in: textView.string as NSString)
        guard !paragraphs.isEmpty else { return }
        restyleParagraphs(paragraphs, in: textView)
        textView.invalidateIntrinsicContentSize()
    }

    func apply(parent: NativeTextViewWrapper, to textView: NativeTextView, forceRebuild: Bool) {
        self.parent = parent
        let styleChanged = fontName != parent.fontName || fontSize != parent.fontSize
            || !configuration.hasSameStyling(as: parent.configuration)
            || !configuration.taskCheckbox.drawsSame(as: parent.configuration.taskCheckbox)
        configuration = parent.configuration
        cachedExtensionRegistry = configuration.extensionRegistry
        fontName = parent.fontName
        fontSize = parent.fontSize
        textView.configuration = configuration
        textView.isEditable = parent.isEditable
        let spelling = configuration.spellChecking
        let autocorrection: UITextAutocorrectionType = spelling.automaticSpellingCorrection ? .yes : .no
        if textView.autocorrectionType != autocorrection { textView.autocorrectionType = autocorrection }
        let spellChecking: UITextSpellCheckingType = spelling.continuousSpellChecking ? .yes : .no
        if textView.spellCheckingType != spellChecking { textView.spellCheckingType = spellChecking }
        let prediction: UITextInlinePredictionType = spelling.automaticSpellingCorrection ? .default : .no
        if textView.inlinePredictionType != prediction { textView.inlinePredictionType = prediction }
        let quotes: UITextSmartQuotesType = spelling.automaticQuoteSubstitution ? .default : .no
        if textView.smartQuotesType != quotes { textView.smartQuotesType = quotes }
        host?.fitsContent = configuration.heightBehavior == .fitsContent
        textView.textContainerInset = UIEdgeInsets(
            top: configuration.textInsets.vertical,
            left: configuration.textInsets.horizontal,
            bottom: configuration.textInsets.vertical,
            right: configuration.textInsets.horizontal
        )
        textView.tintColor = configuration.theme.bodyText
        let (baseFont, _) = TextStylingService.makeBaseFontAndStyle(
            fontName: fontName, fontSize: fontSize, layoutBridge: textView.layoutBridge, configuration: configuration
        )
        textView.baseFont = baseFont
        if textView.placeholder != parent.placeholder { textView.placeholder = parent.placeholder }

        let documentChanged = documentId != parent.documentId
        documentId = parent.documentId
        if forceRebuild || documentChanged || styleChanged {
            rebuildTextStorageAndStyle(textView, from: parent.text)
            host?.documentDidReload()
        } else if !Self.sameCharacters(parent.text, lastSyncedText), !Self.sameCharacters(parent.text, lastComputedStorage), textView.markedTextRange == nil {
            rebuildTextStorageAndStyle(textView, from: parent.text, restoring: textView.selectedRange)
            host?.documentDidReload()
        }

        if let isFocused = parent.isFocused?.wrappedValue, isFocused != lastFocusRequest {
            lastFocusRequest = isFocused
            DispatchQueue.main.async {
                if isFocused, !textView.isFirstResponder, textView.window != nil {
                    textView.becomeFirstResponder()
                } else if !isFocused, textView.isFirstResponder {
                    textView.resignFirstResponder()
                }
            }
        }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        host?.textViewDidScroll()
    }

    func reportFocusChange(_ focused: Bool) {
        lastFocusRequest = focused
        guard let binding = parent.isFocused, binding.wrappedValue != focused else { return }
        DispatchQueue.main.async { binding.wrappedValue = focused }
    }

    func flushBinding(from textView: NativeTextView) {
        guard !Self.sameCharacters(lastComputedStorage, lastSyncedText) else { return }
        lastSyncedText = lastComputedStorage
        parent.text = lastComputedStorage
    }

    func rebuildTextStorageAndStyle(_ textView: NativeTextView, from text: String, restoring selectionToRestore: NSRange? = nil) {
        isRebuildingDocument = true
        defer { isRebuildingDocument = false }
        let services = configuration.services
        let rawMode = configuration.rawSourceMode
        let displayText: String
        if rawMode {
            displayText = text
            wikiLinkMetadata = [:]
        } else {
            let displayState = WikiLinkService.makeDisplayState(from: text) { services.wikiLinks.name(forID: $0) }
            displayText = displayState.display
            wikiLinkMetadata = displayState.metadata
        }
        parseGeneration &+= 1
        lastSyncedText = text
        lastComputedStorage = text
        let nsDisplay = displayText as NSString
        previousDisplayLength = nsDisplay.length
        parseState.invalidate()
        pendingFenceRunWindow = nil
        previousFenceRunCount = MarkdownDetection.fenceRunCount(in: nsDisplay)
        frontMatterRange = nil
        let fullRange = NSRange(location: 0, length: nsDisplay.length)
        let restoredSelection = selectionToRestore.flatMap { NSMaxRange($0) <= nsDisplay.length ? $0 : nil }
            ?? NSRange(location: min(textView.selectedRange.location, nsDisplay.length), length: 0)

        let (baseFont, paragraph) = TextStylingService.makeBaseFontAndStyle(
            fontName: fontName, fontSize: fontSize, layoutBridge: textView.layoutBridge, configuration: configuration
        )
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: configuration.theme.bodyText,
            .paragraphStyle: paragraph
        ]
        let built = NSMutableAttributedString(string: displayText)
        built.setAttributes(baseAttrs, range: fullRange)

        if rawMode {
            activeTokenIndices = []
            previousStructureBlocks = []
        } else {
            let parsed = parsedDocument(for: displayText)
            frontMatterRange = parsed.blocks.frontMatterRange
            previousStructureBlocks = parsed.blocks
            let editable = !isStylingSuppressed(textView)
            activeTokenIndices = activeTokenIndices(parsed: parsed, selection: restoredSelection, in: nsDisplay, suppressed: !editable)
            let ranges = MarkdownStyler.styleAttributes(
                text: displayText,
                fontName: fontName,
                fontSize: fontSize,
                layoutBridge: textView.layoutBridge,
                caretLocation: editable ? restoredSelection.location : -1,
                selection: editable ? restoredSelection : nil,
                activeTokenIndices: activeTokenIndices,
                wikiLinkIDProvider: { [weak self] range in self?.wikiLinkMetadata[WikiLinkService.RangeKey(range)]?.id },
                precomputedTokens: parsed.tokens,
                classified: parsed.classified,
                precomputedBlocks: parsed.blocks,
                configuration: configuration
            )
            for (range, attrs) in MarkdownStyler.flattenedRuns(ranges, base: baseAttrs, documentLength: fullRange.length) {
                built.setAttributes(attrs, range: range)
            }
        }

        let storage = textView.textStorage
        storage.beginEditing()
        storage.setAttributedString(built)
        storage.endEditing()
        textView.selectedRange = restoredSelection
        textView.typingAttributes = TextStylingService.makeBaseTypingAttributes(
            font: baseFont, paragraphStyle: paragraph, theme: configuration.theme
        )
        textView.refreshPlaceholderVisibility()
        previousActiveTokenIndices = activeTokenIndices
        previousCaretLocation = restoredSelection.location
        previousSelectedRange = restoredSelection
        textView.invalidateIntrinsicContentSize()
    }

    func parsedDocument(for text: String, edit: ParseEditDescriptor? = nil) -> ParsedDocument {
        let length = (text as NSString).length
        if let cachedParsedDocument, cachedParsedLength == length {
            if cachedParseGeneration == parseGeneration { return cachedParsedDocument }
            if let cachedParsedText, DocumentParseState.textsHaveIdenticalUTF16Units(cachedParsedText, text) {
                cachedParseGeneration = parseGeneration
                return cachedParsedDocument
            }
        }
        let tokens = parseState.tokens(for: text, edit: edit, registry: cachedExtensionRegistry)
        var codeTokens: [MarkdownToken] = []
        var blockLatexTokens: [MarkdownToken] = []
        var imageEmbedTokens: [MarkdownToken] = []
        var tableTokens: [MarkdownToken] = []
        var inlineLatexIdx: [(index: Int, token: MarkdownToken)] = []
        var blockLatexIdx: [(index: Int, token: MarkdownToken)] = []
        var imageEmbedIdx: [(index: Int, token: MarkdownToken)] = []
        var imageLinkIdx: [(index: Int, token: MarkdownToken)] = []
        var tableIdx: [(index: Int, token: MarkdownToken)] = []
        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .codeBlock, .inlineCode: codeTokens.append(token)
            case .inlineLatex: inlineLatexIdx.append((index, token))
            case .blockLatex:
                blockLatexTokens.append(token)
                blockLatexIdx.append((index, token))
            case .imageEmbed:
                imageEmbedTokens.append(token)
                imageEmbedIdx.append((index, token))
            case .imageLink: imageLinkIdx.append((index, token))
            case .table:
                tableTokens.append(token)
                tableIdx.append((index, token))
            default: break
            }
        }
        parsedDocumentVersion &+= 1
        let parsed = ParsedDocument(
            tokens: tokens,
            blocks: parseState.currentBlocks,
            codeTokens: codeTokens,
            blockLatexTokens: blockLatexTokens,
            imageEmbedTokens: imageEmbedTokens,
            tableTokens: tableTokens,
            classified: MarkdownStyler.ClassifiedStyleTokens(
                inlineLatex: inlineLatexIdx, blockLatex: blockLatexIdx,
                imageEmbed: imageEmbedIdx, imageLink: imageLinkIdx,
                table: tableIdx, code: codeTokens),
            version: parsedDocumentVersion
        )
        cachedParsedText = text
        cachedParsedLength = length
        cachedParseGeneration = parseGeneration
        cachedParsedDocument = parsed
        return parsed
    }

    func activeTokenIndices(parsed: ParsedDocument, selection: NSRange, in text: NSString, suppressed: Bool) -> Set<Int> {
        if let memo = activeTokenMemo, memo.version == parsed.version,
           memo.selection == selection, memo.suppressed == suppressed {
            return memo.result
        }
        var result = MarkdownDetection.computeActiveTokenIndices(
            selectionRange: selection, tokens: parsed.tokens, in: text, suppressed: suppressed)
        for (idx, token) in parsed.tokens.enumerated() where token.kind == .imageEmbed && result.contains(idx) {
            if !NSLocationInRange(selection.location, token.range) { result.remove(idx) }
        }
        activeTokenMemo = (parsed.version, selection, suppressed, result)
        return result
    }

    private func isStylingSuppressed(_ textView: UITextView) -> Bool {
        !textView.isEditable || !textView.isFirstResponder
    }

    func restyleTextView(_ textView: NativeTextView, paragraphCandidates: [NSRange], parsed: ParsedDocument) {
        guard !configuration.rawSourceMode else { return }
        let (baseFont, paragraphStyle) = TextStylingService.makeBaseFontAndStyle(
            fontName: fontName, fontSize: fontSize, layoutBridge: textView.layoutBridge, configuration: configuration
        )
        let suppressed = isStylingSuppressed(textView)
        TextStylingService.restyle(
            textView: textView,
            layoutBridge: textView.layoutBridge,
            paragraphCandidates: paragraphCandidates,
            baseFont: baseFont,
            paragraphStyle: paragraphStyle,
            caretLocation: suppressed ? -1 : textView.selectedRange.location,
            selection: suppressed ? nil : textView.selectedRange,
            activeTokenIndices: activeTokenIndices,
            wikiLinkIDProvider: { [weak self] range in self?.wikiLinkMetadata[WikiLinkService.RangeKey(range)]?.id },
            precomputedTokens: parsed.tokens,
            classified: parsed.classified,
            precomputedBlocks: parsed.blocks,
            configuration: configuration
        )
    }

    func restyleParagraphs(_ paragraphs: [NSRange], in textView: NativeTextView) {
        let docText = textView.string
        let parsed = parsedDocument(for: docText)
        activeTokenIndices = activeTokenIndices(parsed: parsed, selection: textView.selectedRange,
                                                in: docText as NSString, suppressed: isStylingSuppressed(textView))
        restyleTextView(textView, paragraphCandidates: paragraphs, parsed: parsed)
    }

    func paragraphRanges(in text: NSString, intersecting editedRange: NSRange) -> [NSRange] {
        guard text.length > 0, editedRange.location != NSNotFound else { return [] }
        var start = editedRange.location
        let end = min(NSMaxRange(editedRange), text.length)
        if start >= text.length { start = max(0, text.length - 1) }
        if end <= start { return [text.paragraphRange(for: NSRange(location: start, length: 0))] }
        var ranges: [NSRange] = []
        var cursor = start
        while cursor < end {
            let paragraph = text.paragraphRange(for: NSRange(location: cursor, length: 0))
            ranges.append(paragraph)
            let next = NSMaxRange(paragraph)
            if next <= cursor { break }
            cursor = next
        }
        return ranges
    }

    func tokenRestyleParagraphs(in text: NSString, tokens: [MarkdownToken], current: Set<Int>, previous: Set<Int>) -> [NSRange] {
        var paragraphs: [NSRange] = []
        for idx in current.union(previous) where idx >= 0 && idx < tokens.count {
            let token = tokens[idx]
            guard NSMaxRange(token.range) <= text.length else { continue }
            paragraphs.append(text.paragraphRange(for: token.range))
            if token.kind == .codeBlock || token.kind == .blockLatex {
                for markerRange in token.markerRanges where NSMaxRange(markerRange) <= text.length {
                    paragraphs.append(text.paragraphRange(for: markerRange))
                }
            }
        }
        return paragraphs
    }

    func editWindowTouchesExtensionFence(in text: NSString, around range: NSRange) -> Bool {
        let fences = cachedExtensionRegistry.blockEntries
        guard !fences.isEmpty, range.location != NSNotFound, range.location >= 0,
              NSMaxRange(range) <= text.length else { return false }
        let windowText = text.substring(with: text.lineRange(for: range))
        return fences.contains { windowText.contains($0.fence) }
    }

    func editChangesListStructure(in text: NSString, range: NSRange, replacement: String) -> Bool {
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0 else { return true }
        let (rangeEnd, overflowed) = range.location.addingReportingOverflow(range.length)
        guard !overflowed, rangeEnd <= text.length else { return true }
        guard !replacement.utf16.contains(where: { $0 == 0x0A || $0 == 0x0D }) else { return true }
        let line = text.lineRange(for: NSRange(location: range.location, length: 0))
        var bodyEnd = NSMaxRange(line)
        while bodyEnd > line.location {
            let character = text.character(at: bodyEnd - 1)
            guard character == 0x0A || character == 0x0D else { break }
            bodyEnd -= 1
        }
        guard range.location >= line.location, rangeEnd <= bodyEnd else { return true }
        let before = text.substring(with: NSRange(location: line.location, length: bodyEnd - line.location))
        let after = NSMutableString(string: before)
        after.replaceCharacters(in: NSRange(location: range.location - line.location, length: range.length), with: replacement)
        func prefix(in candidate: String) -> String? {
            let nsCandidate = candidate as NSString
            guard let match = Self.listStructurePrefixRegex.firstMatch(
                in: candidate, range: NSRange(location: 0, length: nsCandidate.length)) else { return nil }
            return nsCandidate.substring(with: match.range)
        }
        return prefix(in: before) != prefix(in: after as String)
    }

    private func fenceRunCensus(fullText: NSString, editedRange: NSRange, lengthDelta: Int, trusted: Bool) -> Int {
        defer { pendingFenceRunWindow = nil }
        guard trusted, let base = pendingFenceRunWindow, lengthDelta != Int.min,
              base.location == editedRange.location,
              editedRange.length - lengthDelta == base.oldLength,
              editedRange.location >= 0, NSMaxRange(editedRange) <= fullText.length else {
            return MarkdownDetection.fenceRunCount(in: fullText)
        }
        return previousFenceRunCount - base.oldCount + MarkdownDetection.fenceRunWindowCount(in: fullText, around: editedRange)
    }

    public func textView(_ textView: UITextView, shouldChangeTextIn affectedCharRange: NSRange, replacementText replacementString: String) -> Bool {
        guard let textView = textView as? NativeTextView else { return true }
        let preText = textView.string
        let preNS = preText as NSString
        let outOfBounds = NSMaxRange(affectedCharRange) > preNS.length
        let isUndoRedo = textView.undoManager?.isUndoing == true || textView.undoManager?.isRedoing == true
        let interactive = !isProgrammaticEdit && !configuration.rawSourceMode && !outOfBounds && !isUndoRedo
            && textView.markedTextRange == nil
        let preEditParsed = interactive ? parsedDocument(for: preText) : nil

        parseGeneration &+= 1
        pendingEditedRange = NSRange(location: affectedCharRange.location, length: replacementString.utf16.count)
        pendingEditCount += 1
        if !outOfBounds {
            pendingFenceRunWindow = (affectedCharRange.location, affectedCharRange.length,
                                     MarkdownDetection.fenceRunWindowCount(in: preNS, around: affectedCharRange))
            pendingExtFenceTouched = editWindowTouchesExtensionFence(in: preNS, around: affectedCharRange)
            let addsBreak = replacementString.utf16.contains { $0 == 0x0A || $0 == 0x0D }
            let removesBreak = affectedCharRange.length > 0
                && preNS.rangeOfCharacter(from: .newlines, options: [], range: affectedCharRange).location != NSNotFound
            let addsTab = replacementString.utf16.contains { $0 == 0x09 }
            let removesTab = affectedCharRange.length > 0
                && preNS.rangeOfCharacter(from: CharacterSet(charactersIn: "\t"), options: [], range: affectedCharRange).location != NSNotFound
            let structural = addsBreak || removesBreak || addsTab || removesTab
                || editChangesListStructure(in: preNS, range: affectedCharRange, replacement: replacementString)
            pendingListStructureEdit = isProgrammaticEdit ? (pendingListStructureEdit || structural) : structural
        } else {
            pendingFenceRunWindow = nil
            pendingExtFenceTouched = false
            pendingListStructureEdit = true
        }
        if isProgrammaticEdit || configuration.rawSourceMode || isUndoRedo { return true }
        if outOfBounds {
            pendingPreEditActiveTokenIndices = nil
            return false
        }
        guard let parsed = preEditParsed else { return true }
        pendingPreEditActiveTokenIndices = activeTokenIndices(
            parsed: parsed, selection: textView.selectedRange, in: preNS, suppressed: isStylingSuppressed(textView))
        let (baseFont, paragraph) = TextStylingService.makeBaseFontAndStyle(
            fontName: fontName, fontSize: fontSize, layoutBridge: textView.layoutBridge, configuration: configuration)
        textView.typingAttributes = TextStylingService.makeBaseTypingAttributes(
            font: baseFont, paragraphStyle: paragraph, theme: configuration.theme)

        if MarkdownInputHandler.handleBlockLatexAutoWrap(textView: textView, affectedCharRange: affectedCharRange,
                                                         replacementString: replacementString,
                                                         blockLatexTokens: parsed.blockLatexTokens) { return false }
        if MarkdownInputHandler.handleImageEmbedAutoWrap(textView: textView, affectedCharRange: affectedCharRange,
                                                         replacementString: replacementString,
                                                         imageEmbedTokens: parsed.imageEmbedTokens) { return false }
        if MarkdownInputHandler.handleTableCellNewline(textView: textView, affectedCharRange: affectedCharRange,
                                                       replacementString: replacementString,
                                                       tableTokens: parsed.tableTokens) { return false }
        return MarkdownInputHandler.handleListInsertion(textView: textView, affectedCharRange: affectedCharRange,
                                                        replacementString: replacementString, codeTokens: parsed.codeTokens)
    }

    public func textViewDidChange(_ textView: UITextView) {
        guard let tv = textView as? NativeTextView else { return }
        tv.refreshPlaceholderVisibility()
        let docString = tv.string
        if configuration.rawSourceMode {
            pendingEditCount = 0
            pendingEditedRange = nil
            guard tv.markedTextRange == nil else { return }
            lastComputedStorage = docString
            syncBinding(docString)
            tv.invalidateIntrinsicContentSize()
            return
        }
        guard tv.markedTextRange == nil else { return }
        let fullText = docString as NSString
        let fullLength = fullText.length
        let safeSelRange = NSRange(location: min(tv.selectedRange.location, fullLength), length: 0)
        let editedRange = pendingEditedRange ?? safeSelRange
        pendingEditedRange = nil
        let singleTrackedEdit = pendingEditCount == 1
        pendingEditCount = 0
        let lengthDelta = previousDisplayLength >= 0 ? fullLength - previousDisplayLength : Int.min
        previousDisplayLength = fullLength
        if !(singleTrackedEdit && lengthDelta != 0 && lengthDelta != Int.min) {
            parseGeneration &+= 1
        }

        let storageState = WikiLinkService.updatedStorageState(
            displayText: docString,
            editedRange: editedRange,
            changeInLength: lengthDelta,
            previousStorage: lastComputedStorage,
            previousMetadata: wikiLinkMetadata
        ) ?? WikiLinkService.makeStorageState(from: docString, existingMetadata: wikiLinkMetadata, textStorage: tv.textStorage)
        wikiLinkMetadata = storageState.metadata
        lastComputedStorage = storageState.storage
        syncBinding(storageState.storage)

        let paragraphRange = fullText.paragraphRange(for: safeSelRange)
        let nextLocation = min(fullLength, NSMaxRange(paragraphRange))
        let previousParagraph = paragraphRange.location > 0
            ? fullText.paragraphRange(for: NSRange(location: paragraphRange.location - 1, length: 0))
            : NSRange(location: NSNotFound, length: 0)
        let nextParagraph = nextLocation < fullLength
            ? fullText.paragraphRange(for: NSRange(location: nextLocation, length: 0))
            : NSRange(location: NSNotFound, length: 0)
        let safeEditedRange = editedRange.location == NSNotFound ? safeSelRange : editedRange
        var candidates: [NSRange] = [previousParagraph, paragraphRange, nextParagraph]
            + paragraphRanges(in: fullText, intersecting: safeEditedRange)
            + [ListGeometry.precedingContentLine(beforeEditedRange: safeEditedRange, in: fullText)].compactMap { $0 }

        let fenceRunCount = fenceRunCensus(fullText: fullText, editedRange: editedRange,
                                           lengthDelta: lengthDelta, trusted: singleTrackedEdit)
        let codeBlockStructureChanged = fenceRunCount != previousFenceRunCount
        previousFenceRunCount = fenceRunCount

        let parsed = parsedDocument(for: docString, edit: singleTrackedEdit
            ? ParseEditDescriptor(editedRange: editedRange, delta: lengthDelta) : nil)
        let preEditActive = pendingPreEditActiveTokenIndices ?? previousActiveTokenIndices
        pendingPreEditActiveTokenIndices = nil
        activeTokenIndices = activeTokenIndices(parsed: parsed, selection: safeSelRange, in: fullText,
                                                suppressed: isStylingSuppressed(tv))

        let extFenceChanged = pendingExtFenceTouched || editWindowTouchesExtensionFence(in: fullText, around: safeEditedRange)
        pendingExtFenceTouched = false
        let previousFrontMatterRange = frontMatterRange
        frontMatterRange = parsed.blocks.frontMatterRange
        let blockStructureScope = BlockStructureChange.changedRange(from: previousStructureBlocks, to: parsed.blocks, lengthDelta: lengthDelta, documentLength: fullLength)
        if let blockStructureScope { candidates.append(blockStructureScope) }
        previousStructureBlocks = parsed.blocks
        if let ownedCodeScope = ListGeometry.ownedCodeScope(ofEditedRange: safeEditedRange, in: fullText, blocks: parsed.blocks) {
            candidates.append(ownedCodeScope)
        }
        let frontMatterStructureChanged = FrontMatter.structureChanged(
            from: previousFrontMatterRange,
            to: frontMatterRange,
            editLocation: safeEditedRange.location,
            delta: lengthDelta
        )
        if codeBlockStructureChanged || extFenceChanged || frontMatterStructureChanged {
            candidates = [NSRange(location: 0, length: fullLength)]
        } else if let frontMatterRange, NSIntersectionRange(frontMatterRange, safeEditedRange).length > 0
                    || NSLocationInRange(safeEditedRange.location, frontMatterRange) {
            candidates.append(frontMatterRange)
        }
        for group in [parsed.classified.inlineLatex, parsed.classified.blockLatex, parsed.classified.imageEmbed, parsed.classified.table] {
            for (_, token) in MarkdownStyler.scopedSlice(group, lo: safeEditedRange.location, hi: NSMaxRange(safeEditedRange))
            where NSIntersectionRange(token.range, safeEditedRange).length > 0 {
                candidates.append(fullText.paragraphRange(for: token.range))
            }
        }
        candidates += tokenRestyleParagraphs(in: fullText, tokens: parsed.tokens,
                                             current: activeTokenIndices, previous: preEditActive)
        let isUndoRedo = tv.undoManager?.isUndoing == true || tv.undoManager?.isRedoing == true
        if let quoteScope = QuoteListGeometry.restyleScope(
            ofEditedRange: safeEditedRange,
            restyledThrough: max(NSMaxRange(paragraphRange), nextParagraph.location == NSNotFound ? 0 : NSMaxRange(nextParagraph)),
            in: fullText, storage: tv.textStorage, blocks: parsed.blocks) {
            candidates.append(quoteScope)
        }
        if pendingListStructureEdit || isUndoRedo || blockStructureScope != nil {
            if let depthScope = ListGeometry.depthScope(ofEditedRange: safeEditedRange, in: fullText, storage: tv.textStorage, itemStarts: ListItemStarts.collect(from: parsed.blocks)) {
                candidates.append(depthScope)
            }
            let blocks = parsed.blocks
            let hasOrderedItem: (NSRange) -> Bool = { range in
                MarkdownStyler.hasOrderedListLine(docString, in: range)
            }
            if let start = blocks.firstIndex(where: { block in
                block.kind == .list
                    && [safeEditedRange, paragraphRange, previousParagraph, nextParagraph]
                        .contains { NSIntersectionRange(block.range, $0).length > 0 }
                    && hasOrderedItem(block.range)
            }) {
                var runEnd = NSMaxRange(blocks[start].range)
                var index = start
                walk: while index < blocks.count {
                    let next = blocks[index]
                    switch next.kind {
                    case .list:
                        guard hasOrderedItem(next.range) else { break walk }
                        runEnd = NSMaxRange(next.range)
                        index += 1
                    case .blank, .listFencedCode: index += 1
                    default: break walk
                    }
                }
                candidates.append(NSRange(location: blocks[start].range.location, length: runEnd - blocks[start].range.location))
            }
        }
        pendingListStructureEdit = false
        restyleTextView(tv, paragraphCandidates: candidates, parsed: parsed)
        previousActiveTokenIndices = activeTokenIndices
        previousCaretLocation = safeSelRange.location
        previousSelectedRange = tv.selectedRange
        tv.invalidateIntrinsicContentSize()
    }

    public func textViewDidChangeSelection(_ textView: UITextView) {
        guard let tv = textView as? NativeTextView, !configuration.rawSourceMode, !isRebuildingDocument else { return }
        guard pendingEditedRange == nil, tv.markedTextRange == nil else { return }
        let selRange = tv.selectedRange
        let docText = tv.string
        let nsText = docText as NSString
        let parsed = parsedDocument(for: docText)
        let prevActive = activeTokenIndices
        activeTokenIndices = activeTokenIndices(parsed: parsed, selection: selRange, in: nsText,
                                                suppressed: isStylingSuppressed(tv))
        let selLoc = selRange.location
        func changed(_ probe: (Int, String) -> NSRange?) -> Bool {
            let before = previousCaretLocation.flatMap { probe($0, docText) }
            let after = probe(selLoc, docText)
            return before?.location != after?.location || before?.length != after?.length
        }
        let paragraphsTouchRevealSyntax: (NSRange?) -> Bool = { range in
            guard let range, range.length > 0 else { return false }
            let clamped = NSIntersectionRange(range, NSRange(location: 0, length: nsText.length))
            guard clamped.length > 0 else { return false }
            let span = nsText.paragraphRange(for: clamped)
            return ["- [", "* [", "+ ["].contains { nsText.range(of: $0, options: [], range: span).location != NSNotFound }
        }
        let selectionSpanChanged = previousSelectedRange != selRange
            && ((previousSelectedRange?.length ?? 0) > 0 || selRange.length > 0)
            && (paragraphsTouchRevealSyntax(previousSelectedRange) || paragraphsTouchRevealSyntax(selRange))
        let needsRestyle = activeTokenIndices != prevActive
            || changed(MarkdownStyler.taskSyntaxRange(at:in:))
            || changed(MarkdownStyler.hrLineRange(at:in:))
            || changed(MarkdownStyler.bulletSyntaxRange(at:in:))
            || selectionSpanChanged
        if needsRestyle, nsText.length > 0 {
            let caretParagraph = nsText.paragraphRange(for: NSRange(location: min(selLoc, nsText.length), length: 0))
            var candidates: [NSRange] = [caretParagraph]
            if caretParagraph.length == 0 && selLoc > 0 {
                candidates.append(nsText.paragraphRange(for: NSRange(location: selLoc - 1, length: 0)))
            }
            if let prevLoc = previousCaretLocation, prevLoc != selLoc {
                candidates.append(nsText.paragraphRange(for: NSRange(location: min(prevLoc, nsText.length), length: 0)))
            }
            for span in [previousSelectedRange, selRange] where paragraphsTouchRevealSyntax(span) {
                guard let span else { continue }
                let clamped = NSIntersectionRange(span, NSRange(location: 0, length: nsText.length))
                if clamped.length > 0 { candidates.append(nsText.paragraphRange(for: clamped)) }
            }
            let scopeLo = candidates.map(\.location).min() ?? 0
            let scopeHi = candidates.map { NSMaxRange($0) }.max() ?? 0
            for group in [parsed.classified.inlineLatex, parsed.classified.blockLatex, parsed.classified.imageEmbed] {
                for (_, token) in MarkdownStyler.scopedSlice(group, lo: scopeLo, hi: scopeHi) {
                    candidates.append(nsText.paragraphRange(for: token.range))
                }
            }
            candidates += tokenRestyleParagraphs(in: nsText, tokens: parsed.tokens,
                                                 current: activeTokenIndices, previous: previousActiveTokenIndices)
            restyleTextView(tv, paragraphCandidates: candidates, parsed: parsed)
            tv.invalidateIntrinsicContentSize()
        }
        previousActiveTokenIndices = activeTokenIndices
        previousCaretLocation = selLoc
        previousSelectedRange = selRange
    }

    public func textViewDidBeginEditing(_ textView: UITextView) {
        guard let tv = textView as? NativeTextView else { return }
        DispatchQueue.main.async { [weak self, weak tv] in
            guard let self, let tv, tv.isFirstResponder else { return }
            self.restyleForFocusChange(tv)
        }
    }

    public func textViewDidEndEditing(_ textView: UITextView) {
        guard let tv = textView as? NativeTextView else { return }
        flushBinding(from: tv)
        restyleForFocusChange(tv)
    }

    private func restyleForFocusChange(_ tv: NativeTextView) {
        guard !configuration.rawSourceMode else { return }
        let docText = tv.string
        let nsText = docText as NSString
        guard nsText.length > 0 else { return }
        let parsed = parsedDocument(for: docText)
        let before = activeTokenIndices
        activeTokenIndices = activeTokenIndices(parsed: parsed, selection: tv.selectedRange, in: nsText,
                                                suppressed: isStylingSuppressed(tv))
        var candidates = tokenRestyleParagraphs(in: nsText, tokens: parsed.tokens, current: activeTokenIndices, previous: before)
        candidates.append(nsText.paragraphRange(for: NSRange(location: min(tv.selectedRange.location, nsText.length), length: 0)))
        restyleTextView(tv, paragraphCandidates: candidates, parsed: parsed)
        previousActiveTokenIndices = activeTokenIndices
        previousCaretLocation = tv.selectedRange.location
        previousSelectedRange = tv.selectedRange
        tv.invalidateIntrinsicContentSize()
    }

    static func sameCharacters(_ first: String, _ second: String) -> Bool {
        (first as NSString).isEqual(to: second)
    }

    private func syncBinding(_ storage: String) {
        guard !Self.sameCharacters(storage, lastSyncedText) else { return }
        let target = documentId
        DispatchQueue.main.async { [weak self] in
            guard let self, self.documentId == target, Self.sameCharacters(storage, self.lastComputedStorage) else { return }
            self.lastSyncedText = storage
            self.parent.text = storage
        }
    }

    func installTapRecognizer(on textView: NativeTextView) {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        textView.addGestureRecognizer(tap)
        for recognizer in textView.gestureRecognizers ?? [] where recognizer !== tap {
            if let other = recognizer as? UITapGestureRecognizer, other.numberOfTapsRequired == 1 {
                other.require(toFail: tap)
            }
        }
    }

    enum TapTarget {
        case checkbox(range: NSRange, isChecked: Bool)
        case link(url: String)
        case caret(location: Int)
    }

    func tapTarget(at point: CGPoint, in textView: NativeTextView) -> TapTarget? {
        guard !configuration.rawSourceMode else { return nil }
        if textView.isEditable, let hit = textView.taskCheckboxHit(at: point) {
            return .checkbox(range: hit.range, isChecked: hit.isChecked)
        }
        let storage = textView.textStorage
        guard storage.length > 0, let index = textView.characterIndex(at: point) else { return nil }
        for candidate in [index, index - 1] where candidate >= 0 && candidate < storage.length {
            var linkRange = NSRange(location: NSNotFound, length: 0)
            guard let link = storage.attribute(.link, at: candidate, longestEffectiveRange: &linkRange,
                                               in: NSRange(location: 0, length: storage.length)),
                  let glyphRect = textView.rect(forCharacterRange: NSRange(location: candidate, length: 1)),
                  glyphRect.insetBy(dx: -2, dy: -4).contains(point) else { continue }
            let tokens = parsedDocument(for: textView.string).tokens
            let tokenIndex = tokens.firstIndex { ($0.kind == .link || $0.kind == .wikiLink) && NSLocationInRange(candidate, $0.range) }
            if let tokenIndex, activeTokenIndices.contains(tokenIndex), textView.isFirstResponder {
                return nil
            }
            if textView.isEditable, linkRange.length >= 3 {
                let token = tokenIndex.map { tokens[$0] }
                let fraction = glyphRect.width > 0 ? (point.x - glyphRect.minX) / glyphRect.width : 0.5
                if candidate == linkRange.location, fraction <= 0.3 {
                    return .caret(location: token?.range.location ?? linkRange.location)
                }
                if candidate == NSMaxRange(linkRange) - 1, fraction >= 0.7 {
                    return .caret(location: token.map { NSMaxRange($0.range) } ?? NSMaxRange(linkRange))
                }
            }
            if let url = link as? URL { return .link(url: url.absoluteString) }
            if let string = link as? String { return .link(url: string) }
        }
        return nil
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let textView = gestureRecognizer.view as? NativeTextView else { return false }
        return tapTarget(at: touch.location(in: textView), in: textView) != nil
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }

    @objc func handleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, let textView = gesture.view as? NativeTextView,
              let target = tapTarget(at: gesture.location(in: textView), in: textView) else { return }
        switch target {
        case .checkbox(let range, let isChecked):
            let replacement = isChecked ? "[ ]" : "[x]"
            let checkboxText = (textView.string as NSString).substring(with: range)
            guard checkboxText.range(of: #"\[[ xX]\]"#, options: .regularExpression) != nil else { return }
            guard textView.shouldChangeText(in: range, replacementString: replacement) else { return }
            textView.textStorage.replaceCharacters(in: range, with: replacement)
            textView.didChangeText()
            restyleParagraphs([(textView.string as NSString).paragraphRange(for: range)], in: textView)
        case .link(let url):
            if let onLinkClick = parent.onLinkClick {
                onLinkClick(url)
            } else if let resolved = URL(string: url) {
                UIApplication.shared.open(resolved)
            }
        case .caret(let location):
            if !textView.isFirstResponder { textView.becomeFirstResponder() }
            textView.selectedRange = NSRange(location: location, length: 0)
            textViewDidChangeSelection(textView)
        }
    }
}

extension MarkdownEditorConfiguration {
    func hasSameStyling(as other: MarkdownEditorConfiguration) -> Bool {
        rawSourceMode == other.rawSourceMode
            && theme.bodyText == other.theme.bodyText
            && theme.link == other.theme.link
            && theme.mutedText == other.theme.mutedText
            && extensionRegistry.fingerprint == other.extensionRegistry.fingerprint
    }
}
#endif
