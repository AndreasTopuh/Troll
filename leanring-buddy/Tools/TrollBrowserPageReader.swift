//
//  TrollBrowserPageReader.swift
//  leanring-buddy
//
//  read_browser_tab: reads the page open in a browser from its Accessibility
//  tree — the tree VoiceOver reads — so logged-in pages and pages built by
//  JavaScript come out as text, the whole page and not only the part on the
//  screen, without scrolling, clicking or a screenshot (read_webpage only
//  downloads the raw HTML: 192 characters of text for the Swift book's
//  "The Basics", which Chrome shows as 2 491 pieces of text). What becomes
//  text is decided by TrollBrowserPageText (pure, unit-tested).
//
//  Chrome builds its page tree only when an assistive app asks for it.
//  Measured 2026-12-22 on Chrome 159, macOS 27.3:
//    - AXManualAccessibility on the app is refused (-25205, reading it too);
//      Electron apps and other Chromium builds accept it, so it is set as well;
//    - AXEnhancedUserInterface answers -25208 but DOES take effect: the page
//      tree appears ~2.1 s later, all at once (two runs: 2.05 s, 2.13 s);
//    - setting it back to false removes the tree at once (0 texts after
//      0.2 s), so Troll leaves it on, as list_ui_elements already does;
//    - minimized windows and background tabs have no page tree at all, and
//      windows on another Space are not in AXWindows;
//    - reading the Swift book page (834 elements, 11 992 characters, most of
//      them below the visible part): 0.13–0.17 s warm, 2.19 s cold
//      (scripts/dev/browserpageprobe).
//  Safari shows its pages without being asked.
//

import AppKit
import ApplicationServices
import Foundation

nonisolated enum TrollBrowserPageReader {
    /// Browsers whose open page can be read through Accessibility.
    static let browserBundleIdentifiers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "org.chromium.Chromium", "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser",
        "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "org.mozilla.firefox",
        "com.apple.Safari", "com.apple.SafariTechnologyPreview"
    ]
    /// WebKit browsers build their page tree without being asked.
    private static let webKitBrowserBundleIdentifiers: Set<String> = ["com.apple.Safari", "com.apple.SafariTechnologyPreview"]
    /// Longest wait for a browser to build its page tree after Troll asked (Chrome needs ~2.1 s).
    static let secondsToWaitForPageTree = 3.0
    /// Longest walk through a page's tree; what was read by then is returned, marked as cut.
    static let secondsForReadingThePage = 0.8
    /// One Accessibility call per element instead of six (24 ms instead of 43 ms for 582 elements).
    private static let elementAttributeNames = ["AXRole", "AXSubrole", "AXValue", "AXTitle", "AXDescription", "AXChildren"] as CFArray
    private static let roleAndChildrenAttributeNames = ["AXRole", "AXChildren"] as CFArray

    /// The page in front of one browser window.
    private struct OpenPage {
        let webAreaElement: AXUIElement
        let pageTitle: String
        let pageURL: String
        let windowTitle: String
    }

    /// read_browser_tab. Runs off the main thread: a cold Chrome makes it wait
    /// ~2 s and a long page costs up to 0.8 s of Accessibility calls, and
    /// neither may freeze Troll's island or cursor.
    @concurrent static func readBrowserTab(browserName requestedBrowserName: String?, tabQuery requestedTabQuery: String?) async -> String {
        guard AXIsProcessTrusted() else {
            return "Error: Troll has no Accessibility permission, so it cannot read the page. Take a screenshot instead."
        }
        let trimmedBrowserName = requestedBrowserName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let browserApplication = browserApplication(named: trimmedBrowserName) else {
            if !trimmedBrowserName.isEmpty {
                return "Error: \(trimmedBrowserName) is not running (or is not a browser Troll can read)."
            }
            return "Error: no browser is running (Chrome, Safari, Arc, Brave, Edge or Firefox)."
        }
        let browserName = browserApplication.localizedName ?? "The browser"
        let tabQuery = requestedTabQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let applicationElement = AXUIElementCreateApplication(browserApplication.processIdentifier)
        let didAskForPageTree = askForPageTreeIfNeeded(applicationElement, bundleIdentifier: browserApplication.bundleIdentifier ?? "")

        // Without a tab query only the front window's page is needed.
        let waitStartDate = Date()
        var (openPages, openWindowCount) = openPagesFrontFirst(of: applicationElement, onlyTheFirst: tabQuery.isEmpty)
        while openPages.isEmpty && openWindowCount > 0 && !Task.isCancelled
                && Date().timeIntervalSince(waitStartDate) < secondsToWaitForPageTree {
            try? await Task.sleep(nanoseconds: 50_000_000)
            (openPages, openWindowCount) = openPagesFrontFirst(of: applicationElement, onlyTheFirst: tabQuery.isEmpty)
        }
        let waitMilliseconds = Int(Date().timeIntervalSince(waitStartDate) * 1000)

        guard openWindowCount > 0 else {
            return "Error: no \(browserName) window is open on the current Space — a page in a minimized window or on another Space cannot be read. Bring the tab forward with switch_browser_tab, then call read_browser_tab again."
        }
        guard !openPages.isEmpty else {
            print("🌐 read_browser_tab: \(browserName) showed no page tree after \(waitMilliseconds) ms\(didAskForPageTree ? " (asked for it)" : "")")
            return "Error: \(browserName) did not show its page to Accessibility within \(Int(secondsToWaitForPageTree)) seconds. Take a screenshot instead."
        }
        guard let chosenPage = openPages.first(where: { openPage in
            TrollBrowserPageText.page(title: openPage.pageTitle, url: openPage.pageURL, windowTitle: openPage.windowTitle, matches: tabQuery)
        }) else {
            let readablePageTitles = openPages.map { $0.pageTitle.isEmpty ? $0.pageURL : $0.pageTitle }.joined(separator: "; ")
            return "Error: no open \(browserName) window shows a tab matching \"\(tabQuery)\" in front. Only the front tab of each open window can be read — switch_browser_tab to it first, then call read_browser_tab again. Readable now: \(readablePageTitles)"
        }

        let readingStartDate = Date()
        let readingDeadline = readingStartDate.addingTimeInterval(secondsForReadingThePage)
        let reading = TrollBrowserPageText.readPage(
            from: chosenPage.webAreaElement,
            factsOf: elementFacts(of:),
            shouldStop: { Date() >= readingDeadline }
        )
        let readingMilliseconds = Int(Date().timeIntervalSince(readingStartDate) * 1000)
        print("🌐 read_browser_tab: \(browserName) \"\(chosenPage.pageTitle.prefix(60))\" — \(reading.characterCount) chars from \(reading.visitedElementCount) elements in \(readingMilliseconds) ms; waited \(waitMilliseconds) ms for the page tree\(didAskForPageTree ? " (asked for it)" : "")\(reading.wasCut ? "; cut" : "")")
        return TrollBrowserPageText.report(
            browserName: browserName,
            pageTitle: chosenPage.pageTitle,
            pageURL: chosenPage.pageURL,
            reading: reading
        )
    }

    // MARK: Which browser

    /// The named browser; otherwise the frontmost app if it is a browser,
    /// otherwise the browser whose window is nearest the front on screen
    /// (the one the user looked at last — Troll's own panels never take the front).
    private static func browserApplication(named requestedBrowserName: String) -> NSRunningApplication? {
        let runningBrowsers = NSWorkspace.shared.runningApplications.filter { runningApplication in
            runningApplication.activationPolicy == .regular
                && browserBundleIdentifiers.contains(runningApplication.bundleIdentifier ?? "")
        }
        if !requestedBrowserName.isEmpty {
            let lowercasedRequestedName = requestedBrowserName.lowercased()
            return runningBrowsers.first { runningBrowser in
                let lowercasedBrowserName = (runningBrowser.localizedName ?? "").lowercased()
                return !lowercasedBrowserName.isEmpty
                    && (lowercasedBrowserName.contains(lowercasedRequestedName) || lowercasedRequestedName.contains(lowercasedBrowserName))
            }
        }
        if let frontmostApplication = NSWorkspace.shared.frontmostApplication,
           runningBrowsers.contains(where: { $0.processIdentifier == frontmostApplication.processIdentifier }) {
            return frontmostApplication
        }
        let onScreenWindowsFrontToBack = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for windowInfo in onScreenWindowsFrontToBack where (windowInfo[kCGWindowLayer as String] as? Int) == 0 {
            guard let ownerProcessIdentifier = windowInfo[kCGWindowOwnerPID as String] as? pid_t else { continue }
            if let browserOwningTheWindow = runningBrowsers.first(where: { $0.processIdentifier == ownerProcessIdentifier }) {
                return browserOwningTheWindow
            }
        }
        return runningBrowsers.first
    }

    /// Chromium and Firefox build their page tree only for assistive apps.
    /// Returns true when Troll had to ask now (Chrome then needs ~2.1 s).
    private static func askForPageTreeIfNeeded(_ applicationElement: AXUIElement, bundleIdentifier: String) -> Bool {
        guard !webKitBrowserBundleIdentifiers.contains(bundleIdentifier) else { return false }
        let isAlreadyOn = (attributeValue("AXEnhancedUserInterface", of: applicationElement) as? Bool) == true
        guard !isAlreadyOn else { return false }
        // The answers are ignored on purpose: Chrome 159 answers -25208 to
        // AXEnhancedUserInterface and still turns it on.
        AXUIElementSetAttributeValue(applicationElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(applicationElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        return true
    }

    // MARK: Which page

    /// The page in front of each open (not minimized) window, the main window
    /// first; `openWindowCount` also counts windows whose page is not there yet.
    private static func openPagesFrontFirst(of applicationElement: AXUIElement, onlyTheFirst: Bool) -> (pages: [OpenPage], openWindowCount: Int) {
        var orderedWindowElements: [AXUIElement] = []
        if let mainWindowElement = elementAttribute("AXMainWindow", of: applicationElement) {
            orderedWindowElements.append(mainWindowElement)
        }
        let allWindowElements = (attributeValue("AXWindows", of: applicationElement) as? [AXUIElement]) ?? []
        for windowElement in allWindowElements where !orderedWindowElements.contains(where: { CFEqual($0, windowElement) }) {
            orderedWindowElements.append(windowElement)
        }

        var openPages: [OpenPage] = []
        var openWindowCount = 0
        for windowElement in orderedWindowElements {
            // Chrome also lists small helper windows without a subrole; they show no page.
            guard (attributeValue("AXSubrole", of: windowElement) as? String) == "AXStandardWindow",
                  (attributeValue("AXMinimized", of: windowElement) as? Bool) != true else { continue }
            openWindowCount += 1
            guard let webAreaElement = pageWebArea(inWindow: windowElement) else { continue }
            let windowTitle = (attributeValue("AXTitle", of: windowElement) as? String) ?? ""
            let webAreaTitle = (attributeValue("AXTitle", of: webAreaElement) as? String) ?? ""
            let pageURL = (attributeValue("AXURL", of: webAreaElement) as? URL)?.absoluteString ?? ""
            openPages.append(OpenPage(
                webAreaElement: webAreaElement,
                pageTitle: webAreaTitle.isEmpty ? windowTitle : webAreaTitle,
                pageURL: pageURL,
                windowTitle: windowTitle
            ))
            if onlyTheFirst { break }
        }
        return (openPages, openWindowCount)
    }

    /// The page a window shows: its biggest web area that has content (a
    /// side panel or docked DevTools are web areas too, but smaller). The
    /// toolbar and tab strip are not searched.
    private static func pageWebArea(inWindow windowElement: AXUIElement) -> AXUIElement? {
        var elementsToVisit = [windowElement]
        var nextIndexToVisit = 0
        var webAreasWithContent: [AXUIElement] = []
        while nextIndexToVisit < elementsToVisit.count && nextIndexToVisit < 3_000 {
            let currentElement = elementsToVisit[nextIndexToVisit]
            nextIndexToVisit += 1
            var attributeValues: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(currentElement, roleAndChildrenAttributeNames, [], &attributeValues) == .success,
                  let values = attributeValues as? [AnyObject], values.count == 2 else { continue }
            let role = (values[0] as? String) ?? ""
            let childElements = (values[1] as? [AXUIElement]) ?? []
            if role == "AXWebArea" {
                if !childElements.isEmpty {
                    webAreasWithContent.append(currentElement)
                }
                continue
            }
            if role == "AXToolbar" || role == "AXTabGroup" || role == "AXMenuBar" { continue }
            elementsToVisit.append(contentsOf: childElements)
        }
        return webAreasWithContent.max { firstWebArea, secondWebArea in
            frameArea(of: firstWebArea) < frameArea(of: secondWebArea)
        }
    }

    // MARK: Reading Accessibility

    private static func elementFacts(of element: AXUIElement) -> TrollPageElementFacts<AXUIElement>? {
        var attributeValues: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, elementAttributeNames, [], &attributeValues) == .success,
              let values = attributeValues as? [AnyObject], values.count == 6 else { return nil }
        // A missing attribute comes back as an error value, which none of these casts accept.
        let titleText = (values[3] as? String) ?? ""
        let descriptionText = (values[4] as? String) ?? ""
        return TrollPageElementFacts(
            role: (values[0] as? String) ?? "",
            subrole: (values[1] as? String) ?? "",
            textValue: (values[2] as? String) ?? "",
            numberValue: (values[2] as? NSNumber)?.intValue,
            label: titleText.isEmpty ? descriptionText : titleText,
            children: (values[5] as? [AXUIElement]) ?? []
        )
    }

    private static func attributeValue(_ attributeName: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attributeName as CFString, &value) == .success else { return nil }
        return value
    }

    private static func elementAttribute(_ attributeName: String, of element: AXUIElement) -> AXUIElement? {
        guard let value = attributeValue(attributeName, of: element), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func frameArea(of element: AXUIElement) -> CGFloat {
        var elementSize = CGSize.zero
        if let sizeValue = attributeValue("AXSize", of: element), CFGetTypeID(sizeValue) == AXValueGetTypeID() {
            AXValueGetValue(sizeValue as! AXValue, .cgSize, &elementSize)
        }
        return elementSize.width * elementSize.height
    }
}
