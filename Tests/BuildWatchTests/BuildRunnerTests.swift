import Darwin
import Foundation
import XCTest
@testable import BuildWatch

final class BuildRunnerTests: XCTestCase {
    func testTimeoutStopsCommandAndReturnsConventionalStatus() throws {
        let started = ProcessInfo.processInfo.systemUptime
        let result = try BuildRunner().run(
            command: ["/bin/sh", "-c", "while :; do :; done"],
            timeout: 0.1,
            maxLogBytes: 4096
        )

        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.exitCode, 124)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 3)
        XCTAssertTrue(result.log.contains("Command timed out after 0.1 seconds"))
    }

    func testTimeoutStopsDescendantsInTheCommandProcessGroup() throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("buildwatch-timeout-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }

        let result = try BuildRunner().run(
            command: [
                "/bin/sh", "-c",
                "(sleep 1; echo orphan > \"$1\") & while :; do :; done",
                "buildwatch-test", marker.path
            ],
            timeout: 0.1,
            maxLogBytes: 4096
        )

        XCTAssertTrue(result.timedOut)
        usleep(1_200_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "a child process survived the timeout")
    }

    func testLargeOutputKeepsBoundedTailAndMarksTruncation() throws {
        let result = try BuildRunner().run(
            command: ["/bin/sh", "-c", "/usr/bin/yes x | /usr/bin/head -c 300000; printf TAIL-SENTINEL"],
            timeout: 5,
            maxLogBytes: 1024
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertFalse(result.timedOut)
        XCTAssertTrue(result.log.contains("output truncated; showing the last 1024 bytes"))
        XCTAssertTrue(result.log.contains("TAIL-SENTINEL"))
        XCTAssertLessThan(result.log.utf8.count, 1200)
    }

    func testRejectsInvalidResourceLimits() {
        XCTAssertThrowsError(try BuildRunner().run(command: ["true"], timeout: 0))
        XCTAssertThrowsError(try BuildRunner().run(command: ["true"], maxLogBytes: 0))
    }
}
