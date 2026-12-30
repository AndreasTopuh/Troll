//
//  TrollUIElementListing.swift
//  leanring-buddy
//
//  Pure, unit-tested rules for how Troll reads an app's window through the
//  Accessibility tree (list_ui_elements) and how a later click_ui_element /
//  set_text_field finds the element again. The ideas come from NVIDIA NOCA's
//  macOS semantic provider (Apache-2.0); adapted to Troll, no code copied:
//    - A listing is a saved observation: its numbers point at the exact
//      elements it saw. A number never silently means another element; an
//      element that is gone or now shows something else is refused, and the
//      model is told to list again.
//    - The walk is bounded (elements, depth, time) and SAYS when the list is
//      incomplete, so a missing button is not taken as "not there".
//    - States are read (disabled, on/off, selected, focused, expanded), so a
//      screenshot is often not needed to check them.
//    - Password fields never show their value.
//    - `query` searches the window (NOCA's progressive search) and returns
//      at most 20 lines instead of up to 150.
//  The Accessibility calls live in TrollUIAutomation.swift.
//

import Foundation

/// One element of a listing, as the model sees it.
nonisolated struct TrollUIElementDescription: Equatable {
    var number: Int
    /// Role without the "AX" prefix, e.g. "Button".
    var role: String
    var label: String
    /// What a field, slider or pop-up holds, when it differs from the label; nil for protected fields.
    var value: String? = nil
    var isEnabled: Bool = true
    var isFocused: Bool = false
    var isSelected: Bool = false
    /// A checkbox's or radio button's AXValue: 0 off, 1 on, 2 mixed; nil for other roles.
    var checkedValue: Int? = nil
    /// AXExpanded when the element reports it (disclosure triangles, rows, pop-ups).
    var isExpanded: Bool? = nil
    /// A password field: its value is never read out.
    var isProtected: Bool = false

    var stateWords: [String] {
        var words: [String] = []
        if !isEnabled { words.append("disabled") }
        switch checkedValue {
        case 0: words.append("off")
        case 1: words.append("on")
        case 2: words.append("mixed")
        default: break
        }
        if isSelected { words.append("selected") }
        if isFocused { words.append("focused") }
        if isExpanded == true {
            words.append("expanded")
        } else if isExpanded == false && Self.rolesThatOpen.contains(role) {
            words.append("collapsed")
        }
        return words
    }

    /// Roles whose job is to open something. Chromium/Electron report AXExpanded = false on almost
    /// every element (measured in VS Code: 123 of 123), so "collapsed" is only said for these.
    static let rolesThatOpen: Set<String> = ["DisclosureTriangle", "PopUpButton", "MenuButton", "ComboBox"]

    /// e.g. `#9 TextField "Search" = "skydive" [focused]`
    var line: String {
        var text = "#\(number) \(role) \"\(label)\""
        if isProtected {
            text += " = (hidden)"
        } else if let value, !value.isEmpty {
            text += " = \"\(value)\""
        }
        if !stateWords.isEmpty { text += " [\(stateWords.joined(separator: ", "))]" }
        return text
    }
}

/// Which name and value an element shows, from its Accessibility attributes.
nonisolated enum TrollUIElementNaming {
    static let maximumTextLength = 80

    /// Roles whose AXValue is what the user typed or chose, not their name.
    static let rolesWhoseValueIsNotTheirName: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSlider",
        "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXDisclosureTriangle"
    ]

    /// NOCA marks a node protected from AXSecureTextField, the secure-text subrole or AXProtected.
    static func isProtected(role: String, subrole: String?, protectedAttribute: Bool?) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField" || protectedAttribute == true
    }

    /// The label is the first non-empty of title, description, placeholder, help —
    /// and the value only for roles whose value IS their text (static text, links, cells).
    static func label(role: String, title: String?, description: String?, placeholder: String?, help: String?, value: String?, isProtected: Bool) -> String {
        var candidates = [title, description, placeholder, help]
        if !isProtected && !rolesWhoseValueIsNotTheirName.contains(role) {
            candidates.append(value)
        }
        return shortened(candidates.compactMap { $0 }.map(shortened).first { !$0.isEmpty } ?? "")
    }

    /// The value shown after the label, for fields and controls; nil when it adds nothing.
    static func shownValue(role: String, value: String?, label: String, isProtected: Bool) -> String? {
        guard !isProtected, rolesWhoseValueIsNotTheirName.contains(role), role != "AXCheckBox", role != "AXRadioButton" else { return nil }
        guard let value else { return nil }
        let shortenedValue = shortened(value)
        return shortenedValue.isEmpty || shortenedValue == label ? nil : shortenedValue
    }

    /// Invisible direction and zero-width marks (WhatsApp writes "\u{200E}Search"); they break exact matches.
    static let invisibleMarks = CharacterSet(charactersIn: "\u{200B}\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}\u{FEFF}")

    static func shortened(_ text: String) -> String {
        let visibleText = String(String.UnicodeScalarView(text.unicodeScalars.filter { !invisibleMarks.contains($0) }))
        return String(visibleText.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ").prefix(maximumTextLength))
    }
}

/// How far a listing walk may go. NOCA bounds nodes, depth and time and reports which bound it hit.
nonisolated struct TrollUIElementWalkLimits: Equatable {
    var maximumListedElements = 150
    var maximumMatchesForQuery = 20
    var maximumVisitedElements = 4_000
    var maximumTreeDepth = 25
    /// System Settings reads in 0.7–1.8 s and sometimes 2.8 s (measured 2026-12-22); a cut list costs
    /// the model another step, so 3 s — still bounded, unlike before (NOCA's default is 10 s).
    var secondsBudget = 3.0

    static let standard = TrollUIElementWalkLimits()
}

/// Why the walk stopped.
nonisolated enum TrollUIElementWalkEnd: Equatable {
    case wholeWindowRead
    case listFull
    case visitLimitReached
    case timeLimitReached
}

nonisolated struct TrollUIElementWalkResult<Element> {
    var kept: [(description: TrollUIElementDescription, element: Element)]
    /// Every listable element seen (kept or not); numbers run over these.
    var listableCount: Int
    var visitedCount: Int
    var end: TrollUIElementWalkEnd
    /// Children below the depth limit were not read.
    var skippedDeeperParts: Bool
}

/// The breadth-first walk over the tree, with the bounds above. Generic so the rules can be tested without Accessibility.
nonisolated enum TrollUIElementWalk {
    /// - describe: the element's description when it belongs in a listing (number is filled in here), else nil.
    /// - children: the element's children; always asked right after `describe` of the same element
    ///   (the reader fetches role and children in one Accessibility call and relies on this).
    /// - query: keep only elements matching it (all others still get their numbers).
    /// - isPastDeadline: asked before every element.
    static func walk<Element>(
        root: Element,
        limits: TrollUIElementWalkLimits,
        query: String?,
        describe: (Element) -> TrollUIElementDescription?,
        children: (Element) -> [Element],
        isPastDeadline: () -> Bool
    ) -> TrollUIElementWalkResult<Element> {
        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isSearching = !trimmedQuery.isEmpty
        let maximumKept = isSearching ? limits.maximumMatchesForQuery : limits.maximumListedElements

        var kept: [(description: TrollUIElementDescription, element: Element)] = []
        var listableCount = 0
        var visitedCount = 0
        var skippedDeeperParts = false
        var elementsToVisit: [(element: Element, depth: Int)] = [(root, 0)]
        var nextIndexToVisit = 0

        while nextIndexToVisit < elementsToVisit.count {
            if kept.count >= maximumKept {
                return TrollUIElementWalkResult(kept: kept, listableCount: listableCount, visitedCount: visitedCount, end: .listFull, skippedDeeperParts: skippedDeeperParts)
            }
            if visitedCount >= limits.maximumVisitedElements {
                return TrollUIElementWalkResult(kept: kept, listableCount: listableCount, visitedCount: visitedCount, end: .visitLimitReached, skippedDeeperParts: skippedDeeperParts)
            }
            if isPastDeadline() {
                return TrollUIElementWalkResult(kept: kept, listableCount: listableCount, visitedCount: visitedCount, end: .timeLimitReached, skippedDeeperParts: skippedDeeperParts)
            }
            let (currentElement, currentDepth) = elementsToVisit[nextIndexToVisit]
            nextIndexToVisit += 1
            visitedCount += 1

            if var description = describe(currentElement) {
                listableCount += 1
                description.number = listableCount
                if !isSearching || TrollUIElementSearch.matches(description, query: trimmedQuery) {
                    kept.append((description, currentElement))
                }
            }

            let childElements = children(currentElement)
            if currentDepth < limits.maximumTreeDepth {
                elementsToVisit.append(contentsOf: childElements.map { ($0, currentDepth + 1) })
            } else if !childElements.isEmpty {
                skippedDeeperParts = true
            }
        }
        return TrollUIElementWalkResult(kept: kept, listableCount: listableCount, visitedCount: visitedCount, end: .wholeWindowRead, skippedDeeperParts: skippedDeeperParts)
    }
}

/// `query`: every word must appear in the label, value or role (case and accents ignored).
nonisolated enum TrollUIElementSearch {
    static func matches(_ description: TrollUIElementDescription, query: String) -> Bool {
        let searchableText = folded("\(description.label) \(description.isProtected ? "" : description.value ?? "") \(description.role)")
        let queryWords = folded(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        return !queryWords.isEmpty && queryWords.allSatisfy { searchableText.contains($0) }
    }

    /// Exact label matches first, then the rest in window order.
    static func ranked(_ descriptions: [TrollUIElementDescription], query: String) -> [TrollUIElementDescription] {
        let foldedQuery = folded(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let exactMatches = descriptions.filter { folded($0.label) == foldedQuery }
        return exactMatches + descriptions.filter { folded($0.label) != foldedQuery }
    }

    static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

/// The text list_ui_elements returns.
nonisolated enum TrollUIElementListText {
    static func text(
        applicationName: String,
        windowTitle: String?,
        shown: [TrollUIElementDescription],
        listableCount: Int,
        query: String?,
        end: TrollUIElementWalkEnd,
        skippedDeeperParts: Bool,
        limits: TrollUIElementWalkLimits = .standard
    ) -> String {
        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isSearching = !trimmedQuery.isEmpty
        let applicationName = TrollUIElementNaming.shortened(applicationName)
        let shownWindowTitle = TrollUIElementNaming.shortened(windowTitle ?? "")
        let windowPart = shownWindowTitle.isEmpty ? "" : " — window \"\(shownWindowTitle)\""

        var lines: [String] = []
        if shown.isEmpty {
            if isSearching {
                lines.append("Nothing in \(applicationName)\(windowPart) matches \"\(trimmedQuery)\" (\(listableCount) elements read). Try another word, list without a query, or take a screenshot.")
            } else {
                lines.append("No labeled elements found in \(applicationName)\(windowPart). Use a screenshot and click by coordinates instead.")
            }
        } else {
            let heading = isSearching
                ? "\(shown.count) element\(shown.count == 1 ? "" : "s") in \(applicationName)\(windowPart) match \"\(trimmedQuery)\""
                : "Elements in \(applicationName)\(windowPart)"
            lines.append(heading + " (use the number with click_ui_element / set_text_field; a number stays valid until that element changes or disappears):")
            let ordered = isSearching ? TrollUIElementSearch.ranked(shown, query: trimmedQuery) : shown
            lines.append(contentsOf: ordered.map(\.line))
        }

        switch end {
        case .wholeWindowRead:
            break
        case .listFull:
            lines.append(isSearching
                ? "Only the first \(limits.maximumMatchesForQuery) matches are shown; there may be more — use a more specific query."
                : "Only the first \(limits.maximumListedElements) elements are shown; the window has more — pass query to search it, or take a screenshot.")
        case .visitLimitReached, .timeLimitReached:
            lines.append("The window is large: reading stopped early, so this list is INCOMPLETE — something missing here may still be on screen. Pass query to search for it, or take a screenshot.")
        }
        if skippedDeeperParts && end == .wholeWindowRead {
            lines.append("Some deeply nested parts of the window were not read.")
        }
        return lines.joined(separator: "\n")
    }
}

/// Why a number or label from a listing may not be acted on.
nonisolated enum TrollUIElementReferenceProblem: Error, Equatable, LocalizedError {
    case noListing(number: Int)
    case notInListing(number: Int, highestNumber: Int)
    case gone(number: Int, label: String)
    case changed(number: Int, listedLabel: String, liveLabel: String)
    case labelDoesNotMatch(number: Int, listedLabel: String, requestedLabel: String)

    var errorDescription: String? {
        switch self {
        case .noListing(let number):
            return "#\(number) does not refer to anything: call list_ui_elements for this app first, then use its numbers."
        case .notInListing(let number, let highestNumber):
            return "#\(number) is not in the latest list_ui_elements result (it has #1–#\(highestNumber), or was searched with a query). Call list_ui_elements again."
        case .gone(let number, let label):
            return "#\(number) \"\(label)\" is no longer on screen — the window changed. Call list_ui_elements again; nothing was clicked."
        case .changed(let number, let listedLabel, let liveLabel):
            return "#\(number) now shows \"\(liveLabel)\" instead of \"\(listedLabel)\" — the window changed. Call list_ui_elements again; nothing was clicked."
        case .labelDoesNotMatch(let number, let listedLabel, let requestedLabel):
            return "#\(number) is \"\(listedLabel)\", not \"\(requestedLabel)\". Check the number; nothing was clicked."
        }
    }
}

/// Finding the element a click or fill means, the NOCA way: numbers are exact, never re-resolved.
nonisolated enum TrollUIElementReference {
    /// Decides whether `number` from the saved listing may be acted on.
    /// - liveLabel: the element's label read again now; nil when the element no longer exists.
    static func checkNumber(
        _ number: Int,
        requestedLabel: String?,
        listing: [TrollUIElementDescription]?,
        liveLabel: (Int) -> String?
    ) -> Result<TrollUIElementDescription, TrollUIElementReferenceProblem> {
        guard let listing else { return .failure(.noListing(number: number)) }
        guard let listedDescription = listing.first(where: { $0.number == number }) else {
            return .failure(.notInListing(number: number, highestNumber: listing.map(\.number).max() ?? 0))
        }
        let trimmedRequestedLabel = requestedLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedRequestedLabel.isEmpty && !mentions(listedDescription, labelFragment: trimmedRequestedLabel) {
            return .failure(.labelDoesNotMatch(number: number, listedLabel: listedDescription.label, requestedLabel: trimmedRequestedLabel))
        }
        guard let currentLabel = liveLabel(number) else {
            return .failure(.gone(number: number, label: listedDescription.label))
        }
        if currentLabel != listedDescription.label {
            return .failure(.changed(number: number, listedLabel: listedDescription.label, liveLabel: currentLabel))
        }
        return .success(listedDescription)
    }

    /// The best element for a label: exact label first, then a label containing it, then a value containing it;
    /// among equals the preferred roles first, then window order.
    static func bestMatch(in listing: [TrollUIElementDescription], labelFragment: String, preferredRoles: Set<String>) -> TrollUIElementDescription? {
        let trimmedFragment = labelFragment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFragment.isEmpty else { return nil }
        let foldedFragment = TrollUIElementSearch.folded(trimmedFragment)
        let exactLabelMatches = listing.filter { TrollUIElementSearch.folded($0.label) == foldedFragment }
        let labelMatches = listing.filter { TrollUIElementSearch.folded($0.label).contains(foldedFragment) }
        let valueMatches = listing.filter { !$0.isProtected && TrollUIElementSearch.folded($0.value ?? "").contains(foldedFragment) }
        for candidates in [exactLabelMatches, labelMatches, valueMatches] where !candidates.isEmpty {
            return candidates.first { preferredRoles.contains($0.role) } ?? candidates.first
        }
        return nil
    }

    /// The requested label names this element: its label or value contains it, or every word of it
    /// appears in the label, value or role ("Send button" names Button "Send message"); case and accents ignored.
    static func mentions(_ description: TrollUIElementDescription, labelFragment: String) -> Bool {
        let foldedFragment = TrollUIElementSearch.folded(labelFragment)
        return TrollUIElementSearch.folded(description.label).contains(foldedFragment)
            || (!description.isProtected && TrollUIElementSearch.folded(description.value ?? "").contains(foldedFragment))
            || TrollUIElementSearch.matches(description, query: labelFragment)
    }
}
