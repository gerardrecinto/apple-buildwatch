import BuildWatch
import XCTest

final class LogClassifierTests: XCTestCase {
    func testClassifiesXCTestFailure() throws {
        let log = try fixture("xcodebuild-test-failure.log")
        let result = LogClassifier().analyze(
            log: log,
            git: GitContext(branch: "feature/media-cache", sha: "abc1234", changedFiles: ["Tests/MediaPlaybackTests.swift"])
        )

        XCTAssertEqual(result.failureKind, .testFailure)
        XCTAssertGreaterThan(result.confidence, 0.80)
        XCTAssertEqual(result.likelyOwner.owner, "Media")
        XCTAssertEqual(result.likelyOwner.confidence, .medium)
        XCTAssertEqual(result.likelyOwner.source, .gitHistoryHeuristic)
        XCTAssertFalse(result.evidence.isEmpty)
        XCTAssertFalse(result.stackFrames.isEmpty)
    }

    // Both Swift Testing fixtures are excerpts from a real `swift test` run
    // using Xcode 27.2 (27B52), Apple Swift 6.4.2.
    func testClassifiesSwiftTestingFailure() throws {
        let log = try fixture("swift-testing-xcode-27.2-failure.log")
        let result = LogClassifier().analyze(log: log)

        XCTAssertEqual(result.failureKind, .testFailure)
        XCTAssertTrue(result.evidence.contains { $0.text.contains("recorded an issue") })
        XCTAssertTrue(result.evidence.contains { $0.text.contains("Test run") })
    }

    func testPassingSwiftTestingRunIsNotClassifiedAsFailure() throws {
        let log = try fixture("swift-testing-xcode-27.2-passing.log")
        let result = LogClassifier().analyze(log: log, exitCode: 0)

        XCTAssertEqual(result.status, "passed")
        XCTAssertEqual(result.failureKind, .unknown)
    }

    func testClassifiesMakeLinkerError() throws {
        let log = try fixture("make-linker-error.log")
        let result = LogClassifier().analyze(log: log)

        XCTAssertEqual(result.failureKind, .linkerError)
        XCTAssertTrue(result.summary.localizedCaseInsensitiveContains("link"))
    }

    func testClassifiesSimulatorFailureBeforeGenericTimeout() throws {
        let log = try fixture("xcodebuild-simulator-timeout.log")
        let result = LogClassifier().analyze(log: log)

        XCTAssertEqual(result.failureKind, .simulatorFailure)
        XCTAssertTrue(result.suggestedAction.localizedCaseInsensitiveContains("simulator"))
    }

    func testMarkdownReportContainsActionableFields() throws {
        let log = try fixture("xcodebuild-compiler-error.log")
        let result = LogClassifier().analyze(log: log)
        let markdown = ReportWriter().markdown(result)

        XCTAssertTrue(markdown.contains("| Failure | compiler_error |"))
        XCTAssertTrue(markdown.contains("## Suggested Action"))
        XCTAssertTrue(markdown.contains("MediaDecoder.swift"))
    }

    func testClassifiesBuildTimeout() throws {
        let log = try fixture("xcodebuild-build-timeout.log")
        let result = LogClassifier().analyze(log: log)

        XCTAssertEqual(result.failureKind, .timeout)
        XCTAssertTrue(result.suggestedAction.localizedCaseInsensitiveContains("worker"))
    }

    func testClassifiesBareTestFailedBanner() {
        let result = LogClassifier().analyze(log: "** TEST FAILED **\n")

        XCTAssertEqual(result.failureKind, .testFailure)
    }

    func testSpecificDependencyErrorsWinBeforeGenericCompilerError() {
        for log in [
            "Sources/App.swift:1:8: error: no such module 'Payments'",
            "error: package resolution failed: could not resolve package",
            "error: module not found: Analytics"
        ] {
            let result = LogClassifier().analyze(log: log)
            XCTAssertEqual(result.failureKind, .missingDependency, log)
            XCTAssertEqual(result.evidence.first?.text, log)
            XCTAssertTrue(result.suggestedAction.contains("package resolution"))
        }
    }

    func testCompilerErrorsStillClassifyWhenNoDependencySignalExists() {
        let result = LogClassifier().analyze(log: "Sources/App.swift:9:4: error: cannot convert value of type 'Int' to expected argument type 'String'")
        XCTAssertEqual(result.failureKind, .compilerError)
    }

    func testDurationsDoNotLookLikeHttpErrors() {
        let result = LogClassifier().analyze(log: "Executed 12 tests in 0.403 seconds\n")

        XCTAssertNotEqual(result.failureKind, .networkFailure)
    }

    func testSimulatorPathDoesNotOverrideCompilerError() throws {
        let log = try fixture("xcodebuild-compiler-error-simulator-path.log")
        let result = LogClassifier().analyze(log: log)

        XCTAssertEqual(result.failureKind, .compilerError)
    }

    func testTestFailureWinsOverFlakyWording() throws {
        let log = try fixture("xcodebuild-test-failure-with-timeout-wording.log")
        let result = LogClassifier().analyze(log: log)

        XCTAssertEqual(result.failureKind, .testFailure)
    }

    func testSigningWinsOverGenericCompilerErrorLine() {
        let log = "error: Signing for \"App\" requires a development team.\n"
        XCTAssertEqual(LogClassifier().analyze(log: log).failureKind, .codeSigningFailure)
    }

    func testLinkerWinsOverClangErrorPrefix() throws {
        let log = try fixture("make-linker-error.log")
        XCTAssertEqual(LogClassifier().analyze(log: log).failureKind, .linkerError)
    }

    func testSimulatorTimeoutWinsOverGenericTimeout() throws {
        let log = try fixture("xcodebuild-simulator-timeout.log")
        XCTAssertEqual(LogClassifier().analyze(log: log).failureKind, .simulatorFailure)
    }

    func testEveryRuleIsCoveredDirectly() {
        let samples: [(FailureKind, String)] = [
            (.codeSigningFailure, "No signing certificate \"iOS Development\" found"),
            (.simulatorFailure, "simctl boot failed: timeout waiting for device"),
            (.testFailure, "** TEST FAILED **"),
            (.flakyTestCandidate, "async operation did not complete"),
            (.linkerError, "ld: symbol(s) not found for architecture arm64"),
            (.compilerError, "Foo.swift:3:1: error: cannot find type Foo in scope"),
            (.missingDependency, "package resolution failed for https://example.com/pkg.git"),
            (.networkFailure, "curl: TLS handshake timeout"),
            (.timeout, "Build timed out after 3600 seconds"),
            (.infrastructureFailure, "cp: write failed, No space left on device")
        ]

        XCTAssertEqual(Set(samples.map(\.0)).count, 10)
        for (kind, log) in samples {
            XCTAssertEqual(LogClassifier().analyze(log: log + "\n").failureKind, kind, log)
        }
    }

    func testCoreSimulatorPathAloneIsNotASimulatorFailure() {
        let log = "Writing to /Users/ci/Library/Developer/CoreSimulator/Devices/ABC/data\n"
        XCTAssertNotEqual(LogClassifier().analyze(log: log).failureKind, .simulatorFailure)
    }

    func testSuccessfulBuildMentioningDerivedDataIsPassed() {
        let log = "CompileC /Users/x/Library/Developer/Xcode/DerivedData/App/Build/a.o\n** BUILD SUCCEEDED **\n"

        let analysis = LogClassifier().analyze(log: log)

        XCTAssertEqual(analysis.status, "passed")
        XCTAssertEqual(analysis.failureKind, .unknown)
    }

    func testRunExitingZeroWithXcodeSelectPathIsPassed() {
        let analysis = LogClassifier().analyze(log: "xcode-select -p: /Applications/Xcode.app\n", exitCode: 0)

        XCTAssertEqual(analysis.status, "passed")
        XCTAssertEqual(analysis.failureKind, .unknown)
    }

    func testDerivedDataFailureIsStillInfrastructure() {
        let log = "fatal: unable to write to DerivedData: permission denied\n"

        XCTAssertEqual(LogClassifier().analyze(log: log).failureKind, .infrastructureFailure)
    }

    func testXcodeSelectErrorIsStillInfrastructure() {
        let log = "xcode-select: note: no developer tools were found, requesting install\n"

        XCTAssertEqual(LogClassifier().analyze(log: log).failureKind, .infrastructureFailure)
    }

    private func fixture(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("fixtures")
            .appendingPathComponent(name)
        return try String(contentsOf: url, encoding: .utf8)
    }
}
