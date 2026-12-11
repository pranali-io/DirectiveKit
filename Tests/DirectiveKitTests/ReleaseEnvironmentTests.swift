import Foundation
import XCTest

/// A release build of DirectiveKit reads no environment variable. The only read lives in
/// `DirectiveDebugEnvironment`, inside `#if DEBUG`.
final class ReleaseEnvironmentTests: XCTestCase {
    func testEnvironmentIsReadOnlyInTheDebugOnlyHelper() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let allowed = "DirectiveDebugEnvironment.swift"
        var offenders: [String] = []
        var helperSeen = false
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            let reads = text.contains("ProcessInfo.processInfo.environment") || text.contains("getenv(")
            if url.lastPathComponent == allowed {
                helperSeen = true
                // Every read in the helper sits between `#if DEBUG` and its `#else`.
                for part in text.components(separatedBy: "#if DEBUG").dropFirst() {
                    let release = part.components(separatedBy: "#else").dropFirst().joined()
                    XCTAssertFalse(release.contains("environment"), "environment read outside #if DEBUG")
                }
                let outside = text.components(separatedBy: "#if DEBUG").first ?? ""
                XCTAssertFalse(outside.contains("ProcessInfo.processInfo.environment"))
            } else if reads {
                offenders.append(url.lastPathComponent)
            }
        }
        XCTAssertTrue(helperSeen, "helper file not found; the check would pass vacuously")
        XCTAssertEqual(offenders, [], "environment read outside \(allowed)")
    }
}
