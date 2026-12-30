//
//  FlowLogFileMirror.swift
//  leanring-buddy
//
//  Copies everything the app prints (the 🗣️ 🦙 🦾 🔊 ⚠️ lines) into
//  ~/Library/Logs/Troll/troll.log while still showing it in the Xcode console.
//  The Xcode console is easy to miss, and a file can be read from Terminal
//  (`tail -f ~/Library/Logs/Troll/troll.log`) or the Console app when debugging.
//  The file stays on this Mac and is recreated on every launch.
//

import Foundation

enum FlowLogFileMirror {
    static let logFileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Troll/troll.log")

    /// Held for the app's lifetime; releasing the pipe would stop the mirroring.
    private static var mirroringPipe: Pipe?

    static func start() {
        guard mirroringPipe == nil else { return }

        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: logFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Start a fresh file each launch so it never grows without bound.
        fileManager.createFile(atPath: logFileURL.path, contents: nil)
        guard let logFileHandle = try? FileHandle(forWritingTo: logFileURL) else {
            return
        }

        // Keep a handle to the real stdout (the Xcode console) so output still
        // shows up there after stdout is redirected into the pipe.
        let originalStandardOutputHandle = FileHandle(fileDescriptor: dup(STDOUT_FILENO), closeOnDealloc: true)

        let pipe = Pipe()
        // Without line buffering, print() output into a pipe sits in a buffer
        // and only appears in the file much later (or never, on a crash).
        setvbuf(stdout, nil, _IOLBF, 0)
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)

        pipe.fileHandleForReading.readabilityHandler = { readableHandle in
            let printedData = readableHandle.availableData
            guard !printedData.isEmpty else { return }
            originalStandardOutputHandle.write(printedData)
            logFileHandle.write(printedData)
        }
        mirroringPipe = pipe

        let launchTimestamp = ISO8601DateFormatter().string(from: Date())
        print("📝 Troll log started \(launchTimestamp) → \(logFileURL.path)")
    }
}
