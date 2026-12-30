#!/bin/zsh
# Runs leanring-buddyTests/TrollSiriTests.swift without Xcode: the Swift
# Testing macros are rewritten to plain calls and the tests are compiled with
# only the pure Siri inbox and Troll Care summary (+ the pure Troll Care files) — no app, no Siri.
# Prints one line per test and "ALL PASSED (N tests)" or "FAILURES: N".
PROJECT_DIRECTORY="${0:A:h:h:h}"
SOURCES="$PROJECT_DIRECTORY/leanring-buddy"
TESTS_FILE="$PROJECT_DIRECTORY/leanring-buddyTests/TrollSiriTests.swift"
BUILD_DIRECTORY="${TROLL_DEV_BUILD_DIRECTORY:-${TMPDIR:-/tmp}/troll-dev/siritests}"
mkdir -p "$BUILD_DIRECTORY"
rm -f "$BUILD_DIRECTORY/siritests"
python3 - "$TESTS_FILE" "$BUILD_DIRECTORY/Tests.swift" "$BUILD_DIRECTORY/main.swift" <<'PY'
import re,sys
src=open(sys.argv[1]).read()
src=src.replace('import Testing\n','').replace('@testable import leanring_buddy\n','')
names=re.findall(r'@Test func (\w+)\(\)( async)?',src)
src=src.replace('@Test func','func')
src=re.sub(r'#expect\(', 'expect(', src)
open(sys.argv[2],'w').write(src)
calls='\n'.join(f'    currentTestName = "{n}"; failuresBefore = failureCount; {"await " if a else ""}tests.{n}(); print((failureCount == failuresBefore ? "✅ " : "❌ ") + "{n}")' for n,a in names)
open(sys.argv[3],'w').write(f'''import Foundation
nonisolated(unsafe) var failureCount = 0
nonisolated(unsafe) var currentTestName = ""
nonisolated func expect(_ condition: @autoclosure () -> Bool, file: StaticString = #file, line: UInt = #line) {{
    if !condition() {{ failureCount += 1; print("   ✗ \\(currentTestName) failed at line \\(line)") }}
}}
let tests = TrollSiriTests()
var failuresBefore = 0
Task {{ @MainActor in
{calls}
    print("\\(failureCount == 0 ? "ALL PASSED" : "FAILURES: \\(failureCount)") ({len(names)} tests)")
    exit(failureCount == 0 ? 0 : 1)
}}
RunLoop.main.run()
''')
PY
cd "$BUILD_DIRECTORY" && xcrun swiftc -swift-version 5 -target arm64-apple-macos14.2 -default-isolation MainActor -enable-upcoming-feature NonisolatedNonsendingByDefault -enable-upcoming-feature InferIsolatedConformances -enable-upcoming-feature InferSendableFromCaptures -enable-upcoming-feature DisableOutwardActorInference -enable-upcoming-feature GlobalActorIsolatedTypesUsability -enable-upcoming-feature MemberImportVisibility -o siritests main.swift Tests.swift "$SOURCES/Siri/TrollSiriInbox.swift" "$SOURCES/Siri/TrollCareSiriSummary.swift" "$SOURCES/Wellbeing/TrollWellbeingLogic.swift" "$SOURCES/Wellbeing/TrollCarePatterns.swift" "$SOURCES/Wellbeing/TrollCareSelfReview.swift" "$SOURCES/Wellbeing/TrollBehaviourPatterns.swift" "$SOURCES/Wellbeing/TrollBodySignals.swift" "$SOURCES/Voice/TrollQuestionAnswerGate.swift" 2>&1 | grep -E "error" -A4 | head -40
[ -x ./siritests ] && ./siritests
