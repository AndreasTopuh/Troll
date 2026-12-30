//
//  TrollBrowserPageText.swift
//  leanring-buddy
//
//  The text of an open browser page as read_browser_tab gives it to the
//  agent — pure and unit-tested (leanring-buddyTests/TrollBrowserPageTextTests.swift,
//  also without Xcode: scripts/dev/run_browser_page_text_tests.sh).
//
//  TrollBrowserPageReader walks the page's Accessibility tree (the AXWebArea
//  and everything under it) and hands each element's facts to `readPage`,
//  which decides what becomes text. Measured 2026-12-22 in Chrome 159 on the
//  Swift book's "The Basics":
//    - the words of a paragraph come in pieces that keep their own spaces
//      ("Int" + " for integers, " + "Double" …), and inline code or emphasis
//      are groups whose subrole ends in "StyleGroup" — so pieces are joined
//      as they are, and only real blocks (groups, lists, headings, buttons,
//      rows) start a new line;
//    - a heading's title carries Chrome's " in page link" suffix, so a
//      heading's words come from its children, its title only when it has none;
//    - the page's main part (subrole AXLandmarkMain) is written first and
//      menus / side bars after it, so the character cap is spent on what the
//      page is about (on that page the side menu alone is ~100 links).
//  Text fields are never read (passwords, half-typed text); images are skipped.
//

import Foundation

/// What the reader learned about one element of a page's Accessibility tree.
nonisolated struct TrollPageElementFacts<Element> {
    var role: String
    var subrole: String = ""
    /// AXValue when it is text (the words of an AXStaticText).
    var textValue: String = ""
    /// AXValue when it is a number (a heading's level, 1–6).
    var numberValue: Int? = nil
    /// AXTitle, else AXDescription: the name of a link or button that has no words of its own.
    var label: String = ""
    var children: [Element] = []
}

/// How one element of the page becomes text.
nonisolated enum TrollPageElementKind: Equatable {
    /// AXStaticText: its value is the words.
    case words
    /// Inline code, emphasis…: part of the line it is in.
    case inline
    /// Part of the line it is in; its name is used when it has no words of its own.
    case link
    case heading(level: Int)
    /// A button: a line of its own; its name is used when it has no words of its own.
    case control
    /// A table row stays on one line, its cells separated by " | ".
    case tableRow
    case tableCell
    /// Groups, paragraphs, lists, frames: start a new line.
    case block
    /// Text fields, images, sliders: not read at all.
    case skipped
}

/// What `readPage` found on a page.
nonisolated struct TrollPageReading: Equatable {
    /// The page's main part (AXLandmarkMain); empty when the page marks none.
    var mainText: String
    /// Everything else (menus, side bars, footer) — or the whole page when it marks no main part.
    var otherText: String
    /// The reading stopped before the end of the page (character cap, time or element budget).
    var wasCut: Bool
    var visitedElementCount: Int

    var characterCount: Int { mainText.count + otherText.count }
}

/// Collects page text line by line, up to a character cap.
nonisolated struct TrollPageTextAssembler {
    let characterLimit: Int
    private(set) var lines: [String] = []
    /// Characters in `lines`, counting one newline between lines.
    private(set) var characterCount = 0
    private(set) var wasCut = false
    /// Goes up with every piece that had words, so a link or button can tell
    /// whether its children gave it words of its own.
    private(set) var wordPieceCount = 0
    private var currentLine = ""
    private var prefixForNextLine = ""

    init(characterLimit: Int) {
        self.characterLimit = characterLimit
    }

    var isFull: Bool { wasCut }

    /// Adds a piece of words to the current line, as it is: pieces keep their own spaces.
    mutating func addWords(_ rawText: String) {
        guard !isFull else { return }
        let cleanedText = Self.cleanedWords(rawText)
        if cleanedText.contains(where: { !$0.isWhitespace }) {
            wordPieceCount += 1
        }
        for (segmentIndex, lineSegment) in cleanedText.components(separatedBy: "\n").enumerated() {
            if segmentIndex > 0 {
                finishCurrentLine()
            }
            appendToCurrentLine(lineSegment)
        }
    }

    /// Ends the current line; the next words start a new one (a heading passes its "## ").
    mutating func startNewLine(prefix: String = "") {
        finishCurrentLine()
        prefixForNextLine = prefix
    }

    /// Between two table cells on the same line.
    mutating func addCellSeparator() {
        guard currentLine.contains(where: { !$0.isWhitespace }) else { return }
        currentLine = currentLine.trimmingCharacters(in: .whitespaces) + " | "
    }

    /// Between two blocks that share a line (inside a table cell).
    mutating func addSpaceSeparator() {
        guard !currentLine.isEmpty, currentLine.last != " " else { return }
        currentLine += " "
    }

    mutating func finishedText() -> String {
        finishCurrentLine()
        return lines.joined(separator: "\n")
    }

    private mutating func appendToCurrentLine(_ lineSegment: String) {
        // One enormous line (a minified block) is cut when it ends; stop growing it long before that.
        guard currentLine.count <= characterLimit * 2 else { return }
        if currentLine.isEmpty {
            let segmentWithoutLeadingSpaces = String(lineSegment.drop(while: { $0 == " " }))
            guard !segmentWithoutLeadingSpaces.isEmpty else { return }
            currentLine = prefixForNextLine + segmentWithoutLeadingSpaces
            prefixForNextLine = ""
        } else if currentLine.last == " " && lineSegment.first == " " {
            currentLine += lineSegment.dropFirst()
        } else {
            currentLine += lineSegment
        }
    }

    private mutating func finishCurrentLine() {
        let finishedLine = currentLine.trimmingCharacters(in: .whitespaces)
        currentLine = ""
        guard !finishedLine.isEmpty, !isFull else { return }
        // The same line twice in a row: a link's name next to the same words,
        // or a title the page shows twice.
        guard finishedLine != lines.last else { return }
        let separatorLength = lines.isEmpty ? 0 : 1
        let roomLeft = characterLimit - characterCount - separatorLength
        if finishedLine.count <= roomLeft {
            lines.append(finishedLine)
            characterCount += separatorLength + finishedLine.count
            return
        }
        // The line that crosses the cap is cut at a space; "…" marks the cut.
        let cutLine = Self.cut(finishedLine, toAtMost: roomLeft - 1)
        if !cutLine.isEmpty {
            lines.append(cutLine + "…")
            characterCount += separatorLength + cutLine.count + 1
        }
        wasCut = true
    }

    /// No-break spaces become spaces, tabs become spaces, runs of spaces one
    /// space; invisible characters (zero-width space, word joiner, byte order
    /// mark, soft hyphen) and icon-font glyphs (Unicode private use area,
    /// they read as empty boxes) are dropped. Line breaks stay.
    static func cleanedWords(_ rawText: String) -> String {
        var cleanedScalars = String.UnicodeScalarView()
        var lastScalarWasSpace = false
        for scalar in rawText.unicodeScalars {
            let replacementScalar: Unicode.Scalar?
            switch scalar.value {
            case 0x200B, 0x2060, 0xFEFF, 0x00AD:
                replacementScalar = nil
            case 0xE000...0xF8FF:
                replacementScalar = nil
            case 0x00A0, 0x2007, 0x202F, 0x09, 0x0B, 0x0C:
                replacementScalar = " "
            case 0x0D, 0x2028, 0x2029:
                replacementScalar = "\n"
            default:
                replacementScalar = scalar
            }
            guard let replacementScalar else { continue }
            let isSpace = replacementScalar == " "
            if isSpace && lastScalarWasSpace { continue }
            lastScalarWasSpace = isSpace
            cleanedScalars.append(replacementScalar)
        }
        return String(cleanedScalars)
    }

    /// At most `maximumLength` characters, ending at a space when one is in the second half.
    static func cut(_ text: String, toAtMost maximumLength: Int) -> String {
        guard maximumLength > 0 else { return "" }
        guard text.count > maximumLength else { return text }
        let textPrefix = String(text.prefix(maximumLength))
        if let lastSpaceIndex = textPrefix.lastIndex(of: " "),
           textPrefix.distance(from: textPrefix.startIndex, to: lastSpaceIndex) >= maximumLength / 2 {
            return String(textPrefix[..<lastSpaceIndex]).trimmingCharacters(in: .whitespaces)
        }
        return textPrefix
    }
}

nonisolated enum TrollBrowserPageText {
    /// About 3 000 words: a long article or a video page with its comments shown.
    static let defaultCharacterLimit = 12_000
    /// Deeper than any page measured (the Swift book: 14 levels); guards against loops.
    static let maximumTreeDepth = 120
    static let maximumElementCount = 40_000
    static let otherPartsHeading = "Other parts of the page (menus, side bars, footer):"

    static func kind(role: String, subrole: String, numberValue: Int?) -> TrollPageElementKind {
        switch role {
        case "AXStaticText":
            return .words
        case "AXLink":
            return .link
        case "AXHeading":
            return .heading(level: min(max(numberValue ?? 2, 1), 6))
        case "AXRow":
            return .tableRow
        case "AXCell":
            return .tableCell
        case "AXButton", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXDisclosureTriangle":
            return .control
        case "AXTextField", "AXSecureTextField", "AXSearchField", "AXComboBox",
             "AXImage", "AXSlider", "AXScrollBar", "AXIncrementor", "AXProgressIndicator", "AXValueIndicator":
            return .skipped
        default:
            if subrole == "AXSecureTextField" {
                return .skipped
            }
            if role == "AXGroup" && subrole.hasSuffix("StyleGroup") {
                return .inline
            }
            return .block
        }
    }

    /// Walks a page's tree in reading order and returns its text: the main
    /// part first, the rest after it, together at most `characterLimit`
    /// characters. `factsOf` reads one element (nil = unreadable, skipped);
    /// `shouldStop` is asked once per element (the reader's time budget).
    static func readPage<Element>(
        from rootElement: Element,
        characterLimit: Int = defaultCharacterLimit,
        factsOf: (Element) -> TrollPageElementFacts<Element>?,
        shouldStop: () -> Bool = { false }
    ) -> TrollPageReading {
        var mainAssembler = TrollPageTextAssembler(characterLimit: characterLimit)
        var otherAssembler = TrollPageTextAssembler(characterLimit: characterLimit)
        var hasFinishedMainPart = false
        var visitedElementCount = 0
        var stoppedEarly = false

        func isDoneReading() -> Bool {
            if stoppedEarly || mainAssembler.isFull { return true }
            // After the main part, the rest only fills what the main part left of the cap.
            return hasFinishedMainPart && otherAssembler.characterCount >= characterLimit - mainAssembler.characterCount
        }

        func visit(_ element: Element, depth: Int, isInsideMainPart: Bool, isInsideTableCell: Bool) {
            guard !isDoneReading(), depth <= maximumTreeDepth, let facts = factsOf(element) else { return }
            visitedElementCount += 1
            if visitedElementCount > maximumElementCount || shouldStop() {
                stoppedEarly = true
                return
            }
            let startsMainPart = facts.subrole == "AXLandmarkMain" && !isInsideMainPart
            let writesToMainPart = isInsideMainPart || startsMainPart

            func write(_ change: (inout TrollPageTextAssembler) -> Void) {
                if writesToMainPart {
                    change(&mainAssembler)
                } else {
                    change(&otherAssembler)
                }
            }
            func wordPieceCount() -> Int {
                writesToMainPart ? mainAssembler.wordPieceCount : otherAssembler.wordPieceCount
            }
            func visitChildren(insideTableCell: Bool) {
                for childElement in facts.children {
                    visit(childElement, depth: depth + 1, isInsideMainPart: writesToMainPart, isInsideTableCell: insideTableCell)
                }
            }
            /// Children first; the element's own name only when they gave no words.
            func visitChildrenOrUseLabel(insideTableCell: Bool) {
                let wordPiecesBefore = wordPieceCount()
                visitChildren(insideTableCell: insideTableCell)
                if wordPieceCount() == wordPiecesBefore && !facts.label.isEmpty {
                    write { $0.addWords(" " + facts.label + " ") }
                }
            }
            /// A block on its own line — or, inside a table cell, on the cell's line.
            func visitAsBlock(linePrefix: String, usesLabel: Bool) {
                if isInsideTableCell {
                    write { $0.addSpaceSeparator() }
                } else {
                    write { $0.startNewLine(prefix: linePrefix) }
                }
                if usesLabel {
                    visitChildrenOrUseLabel(insideTableCell: isInsideTableCell)
                } else {
                    visitChildren(insideTableCell: isInsideTableCell)
                }
                if isInsideTableCell {
                    write { $0.addSpaceSeparator() }
                } else {
                    write { $0.startNewLine() }
                }
            }

            switch kind(role: facts.role, subrole: facts.subrole, numberValue: facts.numberValue) {
            case .skipped:
                return
            case .words:
                write { $0.addWords(facts.textValue) }
            case .inline:
                visitChildren(insideTableCell: isInsideTableCell)
            case .link:
                visitChildrenOrUseLabel(insideTableCell: isInsideTableCell)
            case .heading(let level):
                visitAsBlock(linePrefix: String(repeating: "#", count: level) + " ", usesLabel: true)
            case .control:
                visitAsBlock(linePrefix: "", usesLabel: true)
            case .block, .tableRow:
                visitAsBlock(linePrefix: "", usesLabel: false)
            case .tableCell:
                if isInsideTableCell {
                    write { $0.addSpaceSeparator() }
                } else {
                    write { $0.addCellSeparator() }
                }
                visitChildren(insideTableCell: true)
            }

            if startsMainPart {
                hasFinishedMainPart = true
            }
        }

        visit(rootElement, depth: 0, isInsideMainPart: false, isInsideTableCell: false)

        let mainText = mainAssembler.finishedText()
        var otherText = otherAssembler.finishedText()
        var otherTextWasShortened = false
        if !mainText.isEmpty && !otherText.isEmpty {
            let roomForOtherText = characterLimit - mainText.count - otherPartsHeading.count - 2
            if otherText.count > roomForOtherText {
                let shortenedOtherText = TrollPageTextAssembler.cut(otherText, toAtMost: roomForOtherText - 1)
                otherText = shortenedOtherText.isEmpty ? "" : shortenedOtherText + "…"
                otherTextWasShortened = true
            }
        }
        return TrollPageReading(
            mainText: mainText,
            otherText: otherText,
            wasCut: stoppedEarly || mainAssembler.wasCut || otherAssembler.wasCut || otherTextWasShortened,
            visitedElementCount: visitedElementCount
        )
    }

    /// Main part, then the other parts under their own heading.
    static func pageText(of reading: TrollPageReading) -> String {
        if reading.mainText.isEmpty { return reading.otherText }
        if reading.otherText.isEmpty { return reading.mainText }
        return reading.mainText + "\n\n" + otherPartsHeading + "\n" + reading.otherText
    }

    /// What the agent gets back from read_browser_tab.
    static func report(browserName: String, pageTitle: String, pageURL: String, reading: TrollPageReading, characterLimit: Int = defaultCharacterLimit) -> String {
        var reportLines = ["\(browserName) tab: \(pageTitle.isEmpty ? "(no title)" : pageTitle)"]
        if !pageURL.isEmpty {
            reportLines.append("URL: \(pageURL)")
        }
        let pageText = pageText(of: reading)
        if pageText.isEmpty {
            reportLines.append("The page shows no text yet (still loading, or only a picture or video). Take a screenshot to see it.")
            return reportLines.joined(separator: "\n")
        }
        if reading.wasCut {
            reportLines.append("Text of the page, also below the visible part — cut at about \(characterLimit) characters, the page goes on:")
        } else {
            reportLines.append("Text of the whole page, also below the visible part:")
        }
        reportLines.append(pageText)
        return reportLines.joined(separator: "\n")
    }

    /// A tab query matches the page's title, its address or the window's title (any case).
    static func page(title pageTitle: String, url pageURL: String, windowTitle: String, matches tabQuery: String) -> Bool {
        let normalizedQuery = tabQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedQuery.isEmpty else { return true }
        return [pageTitle, pageURL, windowTitle].contains { $0.lowercased().contains(normalizedQuery) }
    }
}
