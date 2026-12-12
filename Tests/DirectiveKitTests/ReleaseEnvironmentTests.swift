import Foundation
import XCTest
@testable import DirectiveKit

/// A release build of DirectiveKit reads no environment variable, and reads the launch arguments nowhere itself.
/// The only environment read lives in `Sources/DirectiveKit/Core/DirectiveDebugEnvironment.swift`, inside
/// `#if DEBUG`. CI also checks the release binary itself (`Scripts/check-release-environment.sh`); this test is
/// the fast tripwire.
///
/// One indirect route stays, by design: `UserDefaults.standard` merges launch arguments, and `DirectiveLexicon`
/// reads a person's saved aliases through it, so a launch argument can stand in for the saved aliases for that
/// run. The rule here is about the process environment. No other file may use `UserDefaults`.
final class ReleaseEnvironmentTests: XCTestCase {
    private static let helperPath = "DirectiveKit/Core/DirectiveDebugEnvironment.swift"
    private static let aliasStorePath = "DirectiveKit/Heuristics/DirectiveLexicon.swift"
    /// Any of these outside the helper fails: every direct route to the environment or the launch arguments
    /// starts with one.
    private static let forbidden = [
        "ProcessInfo", "NSProcessInfo", "getenv", "secure_getenv", "environ", "_NSGetEnviron",
        "CommandLine", "_NSGetArgv", "_NSGetArgc", "NSArgumentDomain",
    ]

    /// True when `token` appears in `text` as a whole identifier (so `environ` does not match `environment`).
    private static func names(_ text: String, _ token: String) -> Bool {
        text.range(of: "\\b\(token)\\b", options: .regularExpression) != nil
    }

    private var sources: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
    }

    func testNoOtherFileTouchesTheEnvironmentOrLaunchArguments() throws {
        let root = sources.standardizedFileURL.path
        var failed: [String] = []
        let files = try XCTUnwrap(FileManager.default.enumerator(
            at: sources, includingPropertiesForKeys: nil, options: [],
            errorHandler: { url, error in failed.append("\(url.path): \(error)"); return true }
        ))
        var scanned = 0
        var offenders: [String] = []
        for case let url as URL in files where url.pathExtension == "swift" {
            let relative = String(url.standardizedFileURL.path.dropFirst(root.count + 1))
            let text = try String(contentsOf: url, encoding: .utf8)
            scanned += 1
            if relative != Self.aliasStorePath, Self.names(text, "UserDefaults") { offenders.append("\(relative): UserDefaults") }
            if relative == Self.helperPath { continue }
            for token in Self.forbidden where Self.names(text, token) { offenders.append("\(relative): \(token)") }
        }
        XCTAssertEqual(failed, [], "could not read part of Sources")
        XCTAssertGreaterThan(scanned, 5, "Sources was not scanned")
        XCTAssertEqual(offenders, [])
    }

    func testTheHelperReadsOnlyInADebugBuild() throws {
        let text = try String(contentsOf: sources.appendingPathComponent(Self.helperPath), encoding: .utf8)
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("//") }
        // One conditional, spelled exactly; nothing that could widen it.
        XCTAssertEqual(lines.filter { $0.hasPrefix("#if") }, ["#if DEBUG"])
        XCTAssertEqual(lines.filter { $0.hasPrefix("#else") || $0.hasPrefix("#elseif") }, ["#else"])
        XCTAssertEqual(lines.filter { $0.hasPrefix("#endif") }, ["#endif"])
        let open = try XCTUnwrap(lines.firstIndex(of: "#if DEBUG"))
        let middle = try XCTUnwrap(lines.firstIndex(of: "#else"))
        let close = try XCTUnwrap(lines.firstIndex(of: "#endif"))
        XCTAssertTrue(open < middle && middle < close)
        // The release branch is the constant and nothing else.
        XCTAssertEqual(Array(lines[(middle + 1)..<close]), ["return false"])
        // Outside the conditional the file names none of the forbidden symbols.
        let outside = (lines[..<open] + lines[(close + 1)...]).joined(separator: "\n")
        for token in Self.forbidden { XCTAssertFalse(Self.names(outside, token), token) }
    }

    /// The debug branch is live: tests build for debug, where the switch turns the echo on and its absence or
    /// any other value leaves it off. A helper that always answered false would pass the two tests above.
    /// The variable is process-wide for the length of this test; all it can do is echo telemetry to the console.
    func testTheSwitchWorksInADebugBuild() {
        let name = "PRANALI_TELEMETRY_DEBUG"
        let before = getenv(name).map { String(cString: $0) }
        defer { if let before { setenv(name, before, 1) } else { unsetenv(name) } }
        #if DEBUG
        setenv(name, "1", 1)
        XCTAssertTrue(DirectiveDebugEnvironment.telemetryEcho())
        setenv(name, "true", 1)
        XCTAssertFalse(DirectiveDebugEnvironment.telemetryEcho())
        unsetenv(name)
        XCTAssertFalse(DirectiveDebugEnvironment.telemetryEcho())
        #else
        setenv(name, "1", 1)
        XCTAssertFalse(DirectiveDebugEnvironment.telemetryEcho())
        #endif
    }
}
