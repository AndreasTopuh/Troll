//
//  TrollUIElementListingTests.swift
//  leanring-buddyTests
//
//  TrollUIElementListing (Tools/TrollUIElementListing.swift): how
//  list_ui_elements describes a window and how click_ui_element /
//  set_text_field find the element again (NOCA-style exact references).
//  Runs without Xcode too: scripts/dev/run_ui_element_tests.sh
//

import Foundation
import Testing
@testable import leanring_buddy

/// A fake Accessibility tree: an element is its index in `nodes`.
private struct FakeTree {
    var nodes: [(description: TrollUIElementDescription?, children: [Int])]

    func walk(limits: TrollUIElementWalkLimits = .standard, query: String? = nil, deadlineAfterVisits: Int? = nil) -> TrollUIElementWalkResult<Int> {
        var deadlineChecks = 0
        return TrollUIElementWalk.walk(
            root: 0,
            limits: limits,
            query: query,
            describe: { nodes[$0].description },
            children: { nodes[$0].children },
            isPastDeadline: {
                deadlineChecks += 1
                guard let deadlineAfterVisits else { return false }
                return deadlineChecks > deadlineAfterVisits
            }
        )
    }

    /// A window holding `count` buttons named "Button 1"…, all one level down.
    static func flatWindow(buttonCount: Int) -> FakeTree {
        var nodes: [(description: TrollUIElementDescription?, children: [Int])] = [(nil, Array(1...buttonCount))]
        for buttonIndex in 1...buttonCount {
            nodes.append((TrollUIElementDescription(number: 0, role: "Button", label: "Button \(buttonIndex)"), []))
        }
        return FakeTree(nodes: nodes)
    }
}

private func button(_ number: Int, _ label: String) -> TrollUIElementDescription {
    TrollUIElementDescription(number: number, role: "Button", label: label)
}

struct TrollUIElementListingTests {
    // MARK: Exact references (NOCA saved observations)

    @Test func aListedNumberActsOnThatExactElement() {
        let listing = [button(1, "Cancel"), button(2, "Send")]
        let result = TrollUIElementReference.checkNumber(2, requestedLabel: nil, listing: listing, liveLabel: { $0 == 2 ? "Send" : "Cancel" })
        #expect(result == .success(button(2, "Send")))
    }

    @Test func aNumberWithoutAListingIsRefusedNotGuessed() {
        let result = TrollUIElementReference.checkNumber(12, requestedLabel: nil, listing: nil, liveLabel: { _ in "Send" })
        #expect(result == .failure(.noListing(number: 12)))
    }

    @Test func aNumberMissingFromTheListingIsRefused() {
        let result = TrollUIElementReference.checkNumber(12, requestedLabel: nil, listing: [button(1, "Cancel"), button(2, "Send")], liveLabel: { _ in "Send" })
        #expect(result == .failure(.notInListing(number: 12, highestNumber: 2)))
    }

    @Test func anElementThatDisappearedIsRefused() {
        let result = TrollUIElementReference.checkNumber(2, requestedLabel: nil, listing: [button(1, "Cancel"), button(2, "Send")], liveLabel: { _ in nil })
        #expect(result == .failure(.gone(number: 2, label: "Send")))
    }

    @Test func anElementThatNowShowsSomethingElseIsRefused() {
        // A reused table cell: same object, different message.
        let listing = [TrollUIElementDescription(number: 5, role: "Cell", label: "Mom: dinner at 7")]
        let result = TrollUIElementReference.checkNumber(5, requestedLabel: nil, listing: listing, liveLabel: { _ in "Boss: meeting moved" })
        #expect(result == .failure(.changed(number: 5, listedLabel: "Mom: dinner at 7", liveLabel: "Boss: meeting moved")))
    }

    @Test func aNumberAndALabelThatDisagreeAreRefused() {
        let result = TrollUIElementReference.checkNumber(1, requestedLabel: "Send", listing: [button(1, "Delete chat"), button(2, "Send")], liveLabel: { _ in "Delete chat" })
        #expect(result == .failure(.labelDoesNotMatch(number: 1, listedLabel: "Delete chat", requestedLabel: "Send")))
    }

    @Test func aLabelWithTheRoleOrOtherCaseStillAgreesWithItsNumber() {
        let listing = [button(1, "Send message")]
        #expect(TrollUIElementReference.checkNumber(1, requestedLabel: "Send button", listing: listing, liveLabel: { _ in "Send message" }) == .success(button(1, "Send message")))
        #expect(TrollUIElementReference.checkNumber(1, requestedLabel: "SEND", listing: listing, liveLabel: { _ in "Send message" }) == .success(button(1, "Send message")))
    }

    @Test func aLabelFindsTheExactNameBeforeALongerOne() {
        let listing = [button(1, "Send later"), button(2, "Send"), TrollUIElementDescription(number: 3, role: "StaticText", label: "Send")]
        #expect(TrollUIElementReference.bestMatch(in: listing, labelFragment: "send", preferredRoles: ["Button"])?.number == 2)
        #expect(TrollUIElementReference.bestMatch(in: listing, labelFragment: "later", preferredRoles: ["Button"])?.number == 1)
        #expect(TrollUIElementReference.bestMatch(in: listing, labelFragment: "  ", preferredRoles: ["Button"]) == nil)
    }

    @Test func aLabelCanNameAFieldByWhatItHolds() {
        let searchField = TrollUIElementDescription(number: 4, role: "TextField", label: "Search", value: "skydive")
        let passwordField = TrollUIElementDescription(number: 5, role: "TextField", label: "Password", value: "hunter2", isProtected: true)
        #expect(TrollUIElementReference.bestMatch(in: [searchField, passwordField], labelFragment: "skydive", preferredRoles: [])?.number == 4)
        #expect(TrollUIElementReference.bestMatch(in: [searchField, passwordField], labelFragment: "hunter2", preferredRoles: []) == nil)
    }

    // MARK: Names, values, states, protection

    @Test func aFieldsTextIsItsValueNotItsName() {
        let label = TrollUIElementNaming.label(role: "AXTextField", title: nil, description: "Search", placeholder: nil, help: nil, value: "skydive", isProtected: false)
        #expect(label == "Search")
        #expect(TrollUIElementNaming.shownValue(role: "AXTextField", value: "skydive", label: label, isProtected: false) == "skydive")
        // Static text has no other name than its value.
        #expect(TrollUIElementNaming.label(role: "AXStaticText", title: nil, description: nil, placeholder: nil, help: nil, value: "3 items", isProtected: false) == "3 items")
        #expect(TrollUIElementNaming.shownValue(role: "AXStaticText", value: "3 items", label: "3 items", isProtected: false) == nil)
    }

    @Test func invisibleDirectionMarksAreDropped() {
        // WhatsApp writes "\u{200E}Search": the mark is invisible and broke exact matches.
        let label = TrollUIElementNaming.label(role: "AXStaticText", title: nil, description: nil, placeholder: nil, help: nil, value: "\u{200E}Search\u{200F}\u{200B}", isProtected: false)
        #expect(label == "Search")
        let listing = [TrollUIElementDescription(number: 1, role: "StaticText", label: label), button(2, "Search later")]
        #expect(TrollUIElementReference.bestMatch(in: listing, labelFragment: "search", preferredRoles: ["Button"])?.number == 1)
    }

    @Test func aPasswordIsNeverReadOut() {
        #expect(TrollUIElementNaming.isProtected(role: "AXTextField", subrole: "AXSecureTextField", protectedAttribute: nil))
        #expect(TrollUIElementNaming.isProtected(role: "AXSecureTextField", subrole: nil, protectedAttribute: nil))
        #expect(TrollUIElementNaming.isProtected(role: "AXTextField", subrole: nil, protectedAttribute: true))
        #expect(!TrollUIElementNaming.isProtected(role: "AXTextField", subrole: nil, protectedAttribute: false))
        // Even a role that normally takes its name from its value.
        #expect(TrollUIElementNaming.label(role: "AXStaticText", title: nil, description: nil, placeholder: nil, help: nil, value: "hunter2", isProtected: true) == "")
        #expect(TrollUIElementNaming.shownValue(role: "AXTextField", value: "hunter2", label: "Password", isProtected: true) == nil)
        let passwordLine = TrollUIElementDescription(number: 3, role: "TextField", label: "Password", value: "hunter2", isProtected: true).line
        #expect(passwordLine == "#3 TextField \"Password\" = (hidden)")
        #expect(!TrollUIElementSearch.matches(TrollUIElementDescription(number: 3, role: "TextField", label: "Password", value: "hunter2", isProtected: true), query: "hunter2"))
    }

    @Test func statesAreShownSoAScreenshotIsNotNeeded() {
        #expect(TrollUIElementDescription(number: 1, role: "Button", label: "Send", isEnabled: false).line == "#1 Button \"Send\" [disabled]")
        #expect(TrollUIElementDescription(number: 2, role: "CheckBox", label: "Remember me", checkedValue: 1).line == "#2 CheckBox \"Remember me\" [on]")
        #expect(TrollUIElementDescription(number: 3, role: "CheckBox", label: "Remember me", checkedValue: 0).line == "#3 CheckBox \"Remember me\" [off]")
        #expect(TrollUIElementDescription(number: 4, role: "RadioButton", label: "This Mac", checkedValue: 1).line == "#4 RadioButton \"This Mac\" [on]")
        #expect(TrollUIElementDescription(number: 5, role: "Tab", label: "General", isSelected: true).line == "#5 Tab \"General\" [selected]")
        #expect(TrollUIElementDescription(number: 6, role: "TextField", label: "To", value: "Mom", isFocused: true).line == "#6 TextField \"To\" = \"Mom\" [focused]")
        #expect(TrollUIElementDescription(number: 7, role: "DisclosureTriangle", label: "Details", isExpanded: false).line == "#7 DisclosureTriangle \"Details\" [collapsed]")
        #expect(TrollUIElementDescription(number: 8, role: "CheckBox", label: "All", checkedValue: 2).line == "#8 CheckBox \"All\" [mixed]")
        #expect(button(9, "OK").line == "#9 Button \"OK\"")
    }

    @Test func collapsedIsShownOnlyWhereOpeningIsTheElementsJob() {
        // Chromium/Electron report AXExpanded = false on almost every element: "collapsed" there is noise.
        #expect(TrollUIElementDescription(number: 1, role: "Button", label: "Go Back", isExpanded: false).line == "#1 Button \"Go Back\"")
        #expect(TrollUIElementDescription(number: 2, role: "StaticText", label: "Inbox", isExpanded: false).line == "#2 StaticText \"Inbox\"")
        #expect(TrollUIElementDescription(number: 3, role: "PopUpButton", label: "Sort", isExpanded: false).line == "#3 PopUpButton \"Sort\" [collapsed]")
        #expect(TrollUIElementDescription(number: 4, role: "MenuButton", label: "More", isExpanded: false).line == "#4 MenuButton \"More\" [collapsed]")
        #expect(TrollUIElementDescription(number: 5, role: "ComboBox", label: "Font", isExpanded: false).line == "#5 ComboBox \"Font\" [collapsed]")
        // An open menu or accordion is worth saying for any role.
        #expect(TrollUIElementDescription(number: 6, role: "Button", label: "Account menu", isExpanded: true).line == "#6 Button \"Account menu\" [expanded]")
    }

    // MARK: Bounded walk

    @Test func aSmallWindowIsReadWhole() {
        let result = FakeTree.flatWindow(buttonCount: 3).walk()
        #expect(result.end == .wholeWindowRead)
        #expect(result.kept.map(\.description.number) == [1, 2, 3])
        #expect(result.kept.map(\.element) == [1, 2, 3])
        #expect(!result.skippedDeeperParts)
    }

    @Test func aFullListSaysSo() {
        var limits = TrollUIElementWalkLimits.standard
        limits.maximumListedElements = 2
        let result = FakeTree.flatWindow(buttonCount: 5).walk(limits: limits)
        #expect(result.end == .listFull)
        #expect(result.kept.count == 2)
        let text = TrollUIElementListText.text(applicationName: "Mail", windowTitle: "Inbox", shown: result.kept.map(\.description), listableCount: result.listableCount, query: nil, end: result.end, skippedDeeperParts: false, limits: limits)
        #expect(text.contains("Only the first 2 elements are shown"))
    }

    @Test func runningOutOfTimeSaysTheListIsIncomplete() {
        let result = FakeTree.flatWindow(buttonCount: 10).walk(deadlineAfterVisits: 3)
        #expect(result.end == .timeLimitReached)
        #expect(result.visitedCount == 3)
        let text = TrollUIElementListText.text(applicationName: "Mail", windowTitle: nil, shown: result.kept.map(\.description), listableCount: result.listableCount, query: nil, end: result.end, skippedDeeperParts: false)
        #expect(text.contains("INCOMPLETE"))
    }

    @Test func tooManyElementsToVisitSaysTheListIsIncomplete() {
        var limits = TrollUIElementWalkLimits.standard
        limits.maximumVisitedElements = 4
        let result = FakeTree.flatWindow(buttonCount: 10).walk(limits: limits)
        #expect(result.end == .visitLimitReached)
        #expect(result.visitedCount == 4)
    }

    @Test func partsBelowTheDepthLimitAreReportedAsSkipped() {
        // window → group → group → button: with a depth limit of 1, the second group's children are not read.
        let tree = FakeTree(nodes: [
            (nil, [1]),
            (nil, [2]),
            (nil, [3]),
            (button(0, "Deep"), [])
        ])
        var limits = TrollUIElementWalkLimits.standard
        limits.maximumTreeDepth = 1
        let result = tree.walk(limits: limits)
        #expect(result.kept.isEmpty)
        #expect(result.skippedDeeperParts)
        #expect(result.end == .wholeWindowRead)
        var deepEnough = TrollUIElementWalkLimits.standard
        deepEnough.maximumTreeDepth = 3
        #expect(tree.walk(limits: deepEnough).kept.map(\.description.label) == ["Deep"])
        #expect(!tree.walk(limits: deepEnough).skippedDeeperParts)
    }

    // MARK: Query (progressive search)

    @Test func aQueryKeepsOnlyMatchesWithTheirWindowNumbers() {
        let result = FakeTree.flatWindow(buttonCount: 12).walk(query: "button 1")
        // "Button 1", "Button 10", "Button 11", "Button 12" — numbered as in the full list.
        #expect(result.kept.map(\.description.number) == [1, 10, 11, 12])
        #expect(result.listableCount == 12)
        #expect(result.end == .wholeWindowRead)
    }

    @Test func aQueryIsNotLimitedByTheListSize() {
        var limits = TrollUIElementWalkLimits.standard
        limits.maximumListedElements = 3
        let result = FakeTree.flatWindow(buttonCount: 12).walk(limits: limits, query: "Button 12")
        #expect(result.kept.map(\.description.number) == [12])
        // More matches than the list size: all of them (up to the 20 a query may show).
        #expect(FakeTree.flatWindow(buttonCount: 12).walk(limits: limits, query: "button").kept.count == 12)
    }

    @Test func aQueryStopsAtTwentyMatches() {
        let result = FakeTree.flatWindow(buttonCount: 30).walk(query: "button")
        #expect(result.kept.count == 20)
        #expect(result.end == .listFull)
        let text = TrollUIElementListText.text(applicationName: "Mail", windowTitle: nil, shown: result.kept.map(\.description), listableCount: result.listableCount, query: "button", end: result.end, skippedDeeperParts: false)
        #expect(text.contains("Only the first 20 matches"))
    }

    @Test func queryWordsMayComeInAnyOrderAndIgnoreAccents() {
        let element = TrollUIElementDescription(number: 1, role: "Button", label: "Créer un événement")
        #expect(TrollUIElementSearch.matches(element, query: "evenement creer"))
        #expect(TrollUIElementSearch.matches(element, query: "button"))
        #expect(!TrollUIElementSearch.matches(element, query: "supprimer"))
        #expect(!TrollUIElementSearch.matches(element, query: "   "))
    }

    @Test func searchResultsPutTheExactNameFirst() {
        let ranked = TrollUIElementSearch.ranked([button(1, "Send later"), button(2, "Send")], query: "send")
        #expect(ranked.map(\.number) == [2, 1])
    }

    // MARK: Text

    @Test func theListNamesTheWindowAndHowToUseTheNumbers() {
        let text = TrollUIElementListText.text(applicationName: "Finder", windowTitle: "Downloads", shown: [button(1, "New Folder")], listableCount: 1, query: nil, end: .wholeWindowRead, skippedDeeperParts: false)
        #expect(text.hasPrefix("Elements in Finder — window \"Downloads\""))
        #expect(text.hasSuffix("#1 Button \"New Folder\""))
        #expect(!text.contains("INCOMPLETE"))
    }

    @Test func anEmptySearchSaysWhatWasSearched() {
        let text = TrollUIElementListText.text(applicationName: "Mail", windowTitle: nil, shown: [], listableCount: 40, query: "archive", end: .wholeWindowRead, skippedDeeperParts: false)
        #expect(text.hasPrefix("Nothing in Mail matches \"archive\" (40 elements read)."))
    }

    @Test func skippedDeepPartsAreMentioned() {
        let text = TrollUIElementListText.text(applicationName: "Code", windowTitle: nil, shown: [button(1, "Run")], listableCount: 1, query: nil, end: .wholeWindowRead, skippedDeeperParts: true)
        #expect(text.contains("deeply nested parts"))
    }
}
