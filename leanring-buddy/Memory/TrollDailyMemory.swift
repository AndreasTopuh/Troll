//
//  TrollDailyMemory.swift
//  leanring-buddy
//
//  Troll's day-by-day memory: every task is appended to a plain Markdown
//  journal, one file per day, in
//      ~/Library/Application Support/Troll/memory/YYYY-MM-DD.md
//  Each entry records the time, what the user asked, the steps Troll took,
//  the result, how long it took and what it cost. The agent reads today's
//  journal before starting (so it doesn't redo finished work) and can look up
//  other days with its `read_memory` tool. The files are readable by the user
//  and stay on this Mac.
//

import Foundation

enum TrollDailyMemory {
    nonisolated static let memoryDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Troll/memory")

    /// Most of today's journal fits in the agent's context; older parts are cut
    /// cleanly on task entry boundaries.
    nonisolated static let maximumJournalCharactersForContext = 5_000

    struct TaskRecord {
        let startDate: Date
        let userRequest: String
        let stepSummaries: [String]
        let resultReport: String
        let didSucceed: Bool
        let durationInSeconds: TimeInterval
        let modelName: String
        let costInDollars: Double?
    }

    nonisolated static func dayFileName(for date: Date) -> String {
        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.dateFormat = "yyyy-MM-dd"
        return dayFormatter.string(from: date) + ".md"
    }

    nonisolated static func journalFileURL(for date: Date) -> URL {
        memoryDirectoryURL.appendingPathComponent(dayFileName(for: date))
    }

    /// Markdown for one task entry (kept short so a day's journal stays readable).
    nonisolated static func formattedEntry(for taskRecord: TaskRecord) -> String {
        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.dateFormat = "HH:mm"
        let statusMark = taskRecord.didSucceed ? "✅" : "⚠️"
        let costText = taskRecord.costInDollars.map { String(format: ", ≈$%.4f", $0) } ?? ""
        let stepLines = taskRecord.stepSummaries.prefix(20).map { "  - \($0)" }.joined(separator: "\n")
        return """
        ## \(timeFormatter.string(from: taskRecord.startDate)) \(statusMark) \(taskRecord.userRequest.prefix(240))
        - Result: \(taskRecord.resultReport.prefix(600))
        - Steps (\(taskRecord.stepSummaries.count)):
        \(stepLines.isEmpty ? "  - (no tools used)" : stepLines)
        - Took \(Int(taskRecord.durationInSeconds))s with \(taskRecord.modelName)\(costText)

        """
    }

    /// Test harnesses turn this off so fake tasks never land in the user's journal.
    nonisolated(unsafe) static var isRecordingEnabled = true

    nonisolated static func append(_ taskRecord: TaskRecord) {
        guard isRecordingEnabled else { return }
        do {
            try FileManager.default.createDirectory(at: memoryDirectoryURL, withIntermediateDirectories: true)
            let journalFileURL = journalFileURL(for: taskRecord.startDate)
            let entryData = Data((formattedEntry(for: taskRecord) + "\n").utf8)
            if FileManager.default.fileExists(atPath: journalFileURL.path) {
                let journalFileHandle = try FileHandle(forWritingTo: journalFileURL)
                try journalFileHandle.seekToEnd()
                try journalFileHandle.write(contentsOf: entryData)
                try journalFileHandle.close()
            } else {
                let dayHeader = "# Troll — \(dayFileName(for: taskRecord.startDate).dropLast(3))\n\n"
                try (Data(dayHeader.utf8) + entryData).write(to: journalFileURL)
            }
            print("🧠 Memory: saved task to \(journalFileURL.lastPathComponent)")
        } catch {
            print("⚠️ Memory: could not save (\(error.localizedDescription))")
        }
    }

    /// The journal for a day, or nil when nothing was recorded that day.
    nonisolated static func journalText(for date: Date) -> String? {
        try? String(contentsOf: journalFileURL(for: date), encoding: .utf8)
    }

    /// Today's journal trimmed to the newest whole task entries, for the agent's context.
    nonisolated static func todaysJournalForContext(now: Date = Date()) -> String? {
        guard let todaysJournal = journalText(for: now), !todaysJournal.isEmpty else { return nil }
        guard todaysJournal.count > maximumJournalCharactersForContext else { return todaysJournal }
        let rawTail = String(todaysJournal.suffix(maximumJournalCharactersForContext))
        if let firstBoundary = rawTail.range(of: "\n## ") {
            return "…(earlier entries cut)\n" + String(rawTail[firstBoundary.lowerBound...].dropFirst())
        }
        return "…(earlier entries cut)\n" + rawTail
    }

    /// Parses the most recent tasks from today's journal so recent task context survives restarts.
    nonisolated static func recentTaskSummariesForHistory(
        fromJournalText journalText: String,
        limit: Int = 6
    ) -> [(userTranscript: String, assistantResponse: String)] {
        guard limit > 0, !journalText.isEmpty else { return [] }
        let sections = journalText.components(separatedBy: "\n## ")
        var extracted: [(userTranscript: String, assistantResponse: String)] = []
        for rawSection in sections {
            let trimmedSection = rawSection.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSection.isEmpty,
                  !trimmedSection.hasPrefix("# Troll"),
                  !trimmedSection.hasPrefix(String(dailySummaryHeading.dropFirst(3))) else {
                continue
            }
            let lines = trimmedSection.components(separatedBy: .newlines)
            guard let headerLine = lines.first else { continue }
            // Header format: "HH:mm ✅ <user request>" (or "⚠️")
            let cleanedHeader = headerLine.replacingOccurrences(of: #"^##\s*"#, with: "", options: .regularExpression)
            let userRequest: String
            if let markRange = cleanedHeader.range(of: " ✅ ") ?? cleanedHeader.range(of: " ⚠️ ") {
                userRequest = String(cleanedHeader[markRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            } else {
                userRequest = cleanedHeader
            }
            guard !userRequest.isEmpty else { continue }
            let resultLine = lines.first(where: { $0.hasPrefix("- Result: ") })
                .map { String($0.dropFirst("- Result: ".count)) } ?? ""
            let pathHints = lines
                .filter { $0.contains(" -> ") || $0.contains(" path=") }
                .prefix(2)
                .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "- ", with: "") }
            let summaryParts = [resultLine] + (pathHints.isEmpty ? [] : ["Steps: \(pathHints.joined(separator: "; "))"])
            let assistantSummary = summaryParts.filter { !$0.isEmpty }.joined(separator: " ")
            if !assistantSummary.isEmpty {
                extracted.append((userTranscript: userRequest, assistantResponse: assistantSummary))
            }
        }
        return Array(extracted.suffix(limit))
    }

    nonisolated static func recentTaskSummariesForHistory(
        now: Date = Date(),
        limit: Int = 6
    ) -> [(userTranscript: String, assistantResponse: String)] {
        guard let journal = journalText(for: now) else { return [] }
        return recentTaskSummariesForHistory(fromJournalText: journal, limit: limit)
    }

    /// Accepts "today", "yesterday", or "YYYY-MM-DD".
    nonisolated static func date(fromDayDescription dayDescription: String, now: Date = Date()) -> Date? {
        let normalizedDescription = dayDescription.lowercased().trimmingCharacters(in: .whitespaces)
        if normalizedDescription.isEmpty || normalizedDescription == "today" || normalizedDescription == "hari ini" { return now }
        if normalizedDescription == "yesterday" || normalizedDescription == "kemarin" {
            return Calendar.current.date(byAdding: .day, value: -1, to: now)
        }
        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.dateFormat = "yyyy-MM-dd"
        return dayFormatter.date(from: normalizedDescription)
    }

    nonisolated static let dailySummaryHeading = "## 📝 Daily summary"

    /// True when the day has a journal with tasks but no summary yet.
    nonisolated static func needsDailySummary(for date: Date) -> Bool {
        guard let dayJournal = journalText(for: date) else { return false }
        return dayJournal.contains("\n## ") && !dayJournal.contains(dailySummaryHeading)
    }

    nonisolated static func appendDailySummary(_ summaryText: String, for date: Date) {
        guard isRecordingEnabled else { return }
        let journalFileURL = journalFileURL(for: date)
        guard let journalFileHandle = try? FileHandle(forWritingTo: journalFileURL) else { return }
        defer { try? journalFileHandle.close() }
        _ = try? journalFileHandle.seekToEnd()
        try? journalFileHandle.write(contentsOf: Data("\n\(dailySummaryHeading)\n\(summaryText.trimmingCharacters(in: .whitespacesAndNewlines))\n".utf8))
        print("🧠 Memory: daily summary written for \(journalFileURL.lastPathComponent)")
    }

    /// Names of the days that have a journal, newest first.
    nonisolated static func recordedDays() -> [String] {
        let journalFileNames = (try? FileManager.default.contentsOfDirectory(atPath: memoryDirectoryURL.path)) ?? []
        return journalFileNames.filter { $0.hasSuffix(".md") }.map { String($0.dropLast(3)) }.sorted(by: >)
    }
}
