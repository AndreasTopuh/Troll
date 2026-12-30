#!/bin/zsh
# Runs the two tool-batch tests of leanring-buddyTests/TrollSpeechAndInterruptTests.swift
# against the REAL TrollAgent.executeToolBatch, without Xcode and without starting the app:
# all app sources (minus the @main file) + the test file are compiled into one small
# program; tools are replaced by the test's own closure, so nothing is clicked or sent.
# No Xcode build needed (no Swift packages since 2026-12-22). Prints
# "ALL EXPECTATIONS HELD" or "FAILED EXPECTATIONS: N".
PROJECT_DIRECTORY="${0:A:h:h:h}"
BUILD_DIRECTORY="${TROLL_DEV_BUILD_DIRECTORY:-${TMPDIR:-/tmp}/troll-dev/agentbatchtests}"
mkdir -p "$BUILD_DIRECTORY"
python3 - "$PROJECT_DIRECTORY/leanring-buddyTests/TrollSpeechAndInterruptTests.swift" "$BUILD_DIRECTORY" <<'PY'
import re, sys
source = open(sys.argv[1]).read()
source = source.replace('import Testing\n', '').replace('@testable import leanring_buddy\n', '').replace('@Test func', 'func')
source = re.sub(r'#expect\(', 'testExpect(', source)
source = re.sub(r'#require\(', 'try testRequire(', source)
open(sys.argv[2] + '/Tests.swift', 'w').write(source)
open(sys.argv[2] + '/TestStubs.swift', 'w').write('''import Foundation
nonisolated func testExpect(_ condition: @autoclosure () throws -> Bool, _ comment: String = "", line: UInt = #line) rethrows {
    if !(try condition()) { expectationFailures += 1; print("   ✗ expectation failed at line \\(line)") }
}
nonisolated func testRequire<Value>(_ value: Value?, _ comment: String = "") throws -> Value { guard let value else { throw NSError(domain: "require", code: 1) }; return value }
nonisolated func testRequire(_ condition: Bool, _ comment: String = "") throws { if !condition { throw NSError(domain: "require", code: 1) } }
''')
open(sys.argv[2] + '/main.swift', 'w').write('''import Foundation
nonisolated(unsafe) var expectationFailures = 0
Task { @MainActor in
    let speechTests = TrollSpeechAndInterruptTests()
    await speechTests.agentToolBatchRunsParallelToolsConcurrentlyPreservesOrderAndSerializesGUI()
    await speechTests.agentToolBatchRunsAnActionChainInOrderAndStopsAtTheFirstFailure()
    print(expectationFailures == 0 ? "ALL EXPECTATIONS HELD" : "FAILED EXPECTATIONS: \\(expectationFailures)")
    exit(expectationFailures == 0 ? 0 : 1)
}
RunLoop.main.run()
''')
PY
rm -f "$BUILD_DIRECTORY/agentbatchtests"
cd "$PROJECT_DIRECTORY/leanring-buddy" || exit 2
xcrun swiftc -swift-version 5 -target arm64-apple-macos14.2 -default-isolation MainActor -enable-upcoming-feature NonisolatedNonsendingByDefault -enable-upcoming-feature InferIsolatedConformances -enable-upcoming-feature InferSendableFromCaptures -enable-upcoming-feature DisableOutwardActorInference -enable-upcoming-feature GlobalActorIsolatedTypesUsability -enable-upcoming-feature MemberImportVisibility -suppress-warnings -o "$BUILD_DIRECTORY/agentbatchtests" $(find . -name "*.swift" -not -path "*/.build/*" -not -name "leanring_buddyApp.swift") "$BUILD_DIRECTORY/Tests.swift" "$BUILD_DIRECTORY/TestStubs.swift" "$BUILD_DIRECTORY/main.swift" 2>&1 | grep -E ": error:|Undefined symbols" -A3 | head -20
cd "$BUILD_DIRECTORY" && [ -x ./agentbatchtests ] && ./agentbatchtests
