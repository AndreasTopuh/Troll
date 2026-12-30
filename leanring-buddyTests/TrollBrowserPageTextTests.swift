//
//  TrollBrowserPageTextTests.swift
//  leanring-buddyTests
//
//  TrollBrowserPageText (Tools/TrollBrowserPageText.swift): how the
//  Accessibility tree of an open browser page becomes the text
//  read_browser_tab gives the agent. The trees here are small copies of what
//  Chrome 159 showed on 2026-12-22 (the Swift book's "The Basics").
//  Runs without Xcode too: scripts/dev/run_browser_page_text_tests.sh
//

import Foundation
import Testing
@testable import leanring_buddy

struct TrollBrowserPageTextTests {
    private struct FakePageElement {
        var facts: TrollPageElementFacts<FakePageElement>
    }

    private func words(_ text: String) -> FakePageElement {
        FakePageElement(facts: TrollPageElementFacts(role: "AXStaticText", textValue: text))
    }

    private func element(_ role: String, subrole: String = "", number: Int? = nil, label: String = "", textValue: String = "", _ children: [FakePageElement] = []) -> FakePageElement {
        FakePageElement(facts: TrollPageElementFacts(role: role, subrole: subrole, textValue: textValue, numberValue: number, label: label, children: children))
    }

    private func read(_ rootElement: FakePageElement, characterLimit: Int = 12_000, shouldStop: () -> Bool = { false }) -> TrollPageReading {
        TrollBrowserPageText.readPage(from: rootElement, characterLimit: characterLimit, factsOf: { $0.facts }, shouldStop: shouldStop)
    }

    private func pageText(_ rootElement: FakePageElement, characterLimit: Int = 12_000) -> String {
        TrollBrowserPageText.pageText(of: read(rootElement, characterLimit: characterLimit))
    }

    @Test func piecesOfOneParagraphAreJoinedWithTheirOwnSpaces() {
        // Chrome: words, inline code (AXCodeStyleGroup) and a link inside one paragraph group.
        let paragraph = element("AXGroup", [
            words("Swift provides many fundamental data types, including "),
            element("AXGroup", subrole: "AXCodeStyleGroup", [words("Int")]),
            words(" for integers, "),
            element("AXGroup", subrole: "AXEmphasisStyleGroup", [words("is")]),
            words(" as described in "),
            element("AXLink", label: "Collection Types", [words("Collection Types")]),
            words(".")
        ])
        #expect(pageText(element("AXWebArea", [paragraph]))
            == "Swift provides many fundamental data types, including Int for integers, is as described in Collection Types.")
    }

    @Test func eachBlockStartsANewLine() {
        let page = element("AXWebArea", [
            element("AXGroup", [words("First paragraph.")]),
            element("AXGroup", [words("Second paragraph.")]),
            element("AXList", [element("AXGroup", [element("AXLink", [words("Basic Operators")])])])
        ])
        #expect(pageText(page) == "First paragraph.\nSecond paragraph.\nBasic Operators")
    }

    @Test func headingsGetMarksAndUseTheirOwnWordsNotTheirTitle() {
        // Chrome's heading title carries " in page link"; the words are in a child link.
        let page = element("AXWebArea", [
            element("AXHeading", number: 1, [words("The Basics")]),
            element("AXHeading", number: 2, label: "Constants and Variables in page link", [
                element("AXLink", label: "Constants and Variables in page link", [words("Constants and Variables"), element("AXGroup")])
            ]),
            element("AXGroup", [words("Constants and variables associate a name with a value.")])
        ])
        #expect(pageText(page) == "# The Basics\n## Constants and Variables\nConstants and variables associate a name with a value.")
    }

    @Test func aLinkOrButtonWithoutWordsIsReadByItsName() {
        let page = element("AXWebArea", [
            element("AXGroup", [element("AXLink", label: "YouTube Home", [element("AXImage")])]),
            element("AXButton", label: "like this video along with 1,234 other people"),
            element("AXButton", label: "Subscribe", [words("Subscribe")])
        ])
        #expect(pageText(page) == "YouTube Home\nlike this video along with 1,234 other people\nSubscribe")
    }

    @Test func textFieldsAndImagesAreNeverRead() {
        let page = element("AXWebArea", [
            element("AXTextField", label: "Search", textValue: "what the user typed", [words("what the user typed")]),
            element("AXGroup", subrole: "AXSecureTextField", [words("hunter2")]),
            element("AXSecureTextField", textValue: "hunter2"),
            element("AXImage", label: "Company logo"),
            element("AXGroup", [words("Visible text.")])
        ])
        #expect(pageText(page) == "Visible text.")
    }

    @Test func theMainPartComesFirstAndTheRestAfterIt() {
        let page = element("AXWebArea", [
            element("AXGroup", subrole: "AXLandmarkNavigation", [element("AXGroup", [element("AXLink", [words("Home")])])]),
            element("AXGroup", subrole: "AXLandmarkMain", [
                element("AXHeading", number: 1, [words("Article")]),
                element("AXGroup", [words("Article body.")])
            ]),
            element("AXGroup", subrole: "AXLandmarkContentInfo", [words("Copyright")])
        ])
        let reading = read(page)
        #expect(reading.mainText == "# Article\nArticle body.")
        #expect(reading.otherText == "Home\nCopyright")
        #expect(TrollBrowserPageText.pageText(of: reading)
            == "# Article\nArticle body.\n\nOther parts of the page (menus, side bars, footer):\nHome\nCopyright")
    }

    @Test func aTableRowStaysOnOneLine() {
        let table = element("AXTable", [
            element("AXRow", [element("AXCell", [words("Lakers")]), element("AXCell", [words("110")])]),
            element("AXRow", [element("AXCell", [element("AXGroup", [words("Celtics")])]), element("AXCell", [words("105")])])
        ])
        #expect(pageText(element("AXWebArea", [table])) == "Lakers | 110\nCeltics | 105")
    }

    @Test func theCapCutsAtASpaceAndTheReportSaysSo() {
        let paragraphs = (1...20).map { paragraphNumber in
            element("AXGroup", [words("Paragraph number \(paragraphNumber) has a few words in it.")])
        }
        let reading = read(element("AXWebArea", paragraphs), characterLimit: 100)
        let text = TrollBrowserPageText.pageText(of: reading)
        #expect(reading.wasCut)
        #expect(text.count <= 100)
        #expect(text.hasSuffix("…"))
        #expect(TrollPageTextAssembler.cut("one two three four", toAtMost: 12) == "one two")
        let report = TrollBrowserPageText.report(browserName: "Google Chrome", pageTitle: "Long", pageURL: "https://example.com", reading: reading, characterLimit: 100)
        #expect(report.contains("cut at about 100 characters"))

        let shortReading = read(element("AXWebArea", [element("AXGroup", [words("Short page.")])]))
        #expect(!shortReading.wasCut)
        let shortReport = TrollBrowserPageText.report(browserName: "Google Chrome", pageTitle: "Short", pageURL: "https://example.com/short", reading: shortReading)
        #expect(shortReport == "Google Chrome tab: Short\nURL: https://example.com/short\nText of the whole page, also below the visible part:\nShort page.")
    }

    @Test func invisibleCharactersAndIconGlyphsAreDropped() {
        #expect(TrollPageTextAssembler.cleanedWords("a\u{00A0}\u{00A0}b\u{200B}c\u{F001}d\te") == "a bcd e")
        #expect(TrollPageTextAssembler.cleanedWords("co\u{00AD}operate") == "cooperate")
        // The joiner inside a family emoji stays.
        #expect(TrollPageTextAssembler.cleanedWords("👨\u{200D}👩\u{200D}👧") == "👨\u{200D}👩\u{200D}👧")
        var assembler = TrollPageTextAssembler(characterLimit: 1_000)
        assembler.addWords("first line\r\nsecond line")
        #expect(assembler.finishedText() == "first line\nsecond line")
    }

    @Test func theSameLineTwiceInARowIsWrittenOnce() {
        let page = element("AXWebArea", [
            element("AXGroup", [words("Same title")]),
            element("AXGroup", [words("Same title")]),
            element("AXGroup", [words("Other")])
        ])
        #expect(pageText(page) == "Same title\nOther")
    }

    @Test func spacesBetweenPiecesAreKeptButNotDoubled() {
        let page = element("AXWebArea", [
            element("AXGroup", [element("AXLink", [words("foo")]), words(" "), element("AXLink", [words("bar")])]),
            element("AXGroup", [words("a "), words(" b")])
        ])
        #expect(pageText(page) == "foo bar\na b")
    }

    @Test func theTimeBudgetStopsTheWalk() {
        let paragraphs = (1...50).map { paragraphNumber in element("AXGroup", [words("Paragraph \(paragraphNumber).")]) }
        var stopQuestionCount = 0
        let reading = read(element("AXWebArea", paragraphs), shouldStop: {
            stopQuestionCount += 1
            return stopQuestionCount > 10
        })
        #expect(reading.wasCut)
        #expect(reading.visitedElementCount <= 11)
    }

    @Test func theRestOnlyFillsWhatTheMainPartLeft() {
        let page = element("AXWebArea", [
            element("AXGroup", subrole: "AXLandmarkMain", [element("AXGroup", [words(String(repeating: "main words ", count: 12))])]),
            element("AXGroup", [words(String(repeating: "menu link ", count: 30))])
        ])
        let reading = read(page, characterLimit: 200)
        #expect(TrollBrowserPageText.pageText(of: reading).count <= 200)
        #expect(reading.mainText.hasPrefix("main words"))
        #expect(reading.wasCut)
    }

    @Test func aTabQueryMatchesTitleAddressOrWindow() {
        let title = "The Basics | Documentation"
        let address = "https://docs.swift.org/swift-book/documentation/the-swift-programming-language/thebasics/"
        #expect(TrollBrowserPageText.page(title: title, url: address, windowTitle: "", matches: "swift.org"))
        #expect(TrollBrowserPageText.page(title: title, url: address, windowTitle: "", matches: "BASICS"))
        #expect(TrollBrowserPageText.page(title: "", url: "", windowTitle: "(386) YouTube - Google Chrome", matches: "youtube"))
        #expect(!TrollBrowserPageText.page(title: title, url: address, windowTitle: "", matches: "youtube"))
        #expect(TrollBrowserPageText.page(title: title, url: address, windowTitle: "", matches: " "))
    }

    @Test func elementKindsFollowTheirRoles() {
        #expect(TrollBrowserPageText.kind(role: "AXHeading", subrole: "", numberValue: nil) == .heading(level: 2))
        #expect(TrollBrowserPageText.kind(role: "AXHeading", subrole: "", numberValue: 9) == .heading(level: 6))
        #expect(TrollBrowserPageText.kind(role: "AXHeading", subrole: "", numberValue: 0) == .heading(level: 1))
        #expect(TrollBrowserPageText.kind(role: "AXGroup", subrole: "AXCodeStyleGroup", numberValue: nil) == .inline)
        #expect(TrollBrowserPageText.kind(role: "AXGroup", subrole: "AXLandmarkMain", numberValue: nil) == .block)
        #expect(TrollBrowserPageText.kind(role: "AXTextArea", subrole: "", numberValue: nil) == .block)
        #expect(TrollBrowserPageText.kind(role: "AXImage", subrole: "", numberValue: nil) == .skipped)
    }

    @Test func aPageWithoutTextSaysSo() {
        let reading = read(element("AXWebArea", [element("AXGroup", subrole: "AXEmptyGroup")]))
        let report = TrollBrowserPageText.report(browserName: "Safari", pageTitle: "", pageURL: "", reading: reading)
        #expect(report == "Safari tab: (no title)\nThe page shows no text yet (still loading, or only a picture or video). Take a screenshot to see it.")
    }
}
