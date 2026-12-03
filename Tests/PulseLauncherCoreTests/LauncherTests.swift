import Darwin
import Foundation
import Security
import XCTest
@testable import PulseLauncherCore

/// The launcher's dry run, without root and without Pulse's certificate: an
/// Apple-signed binary stands in for `pulsed`, with requirements it does or does
/// not satisfy.
final class LauncherTests: XCTestCase {
    private var root: URL!
    /// Satisfied by /bin/ls, like the pinned requirement by a release `pulsed`.
    private let appleRequirement = #"anchor apple and identifier "com.apple.ls""#
    /// The shape of the real pinned requirement; /bin/ls does not satisfy it.
    private let pulseRequirement = #"identifier "com.stormacq.pulse.pulsed" and certificate leaf = H"0123456789abcdef0123456789abcdef01234567""#

    override func setUpWithError() throws {
        // Resolved: /var/folders is a link to /private/var/folders.
        root = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().appendingPathComponent("launcher-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func helperCopy(_ name: String = "pulsed") throws -> String {
        let path = root.appendingPathComponent("App.app-Helpers-\(name)").path
        try FileManager.default.copyItem(atPath: "/bin/ls", toPath: path)
        return path
    }

    private func plan(helper: String, requirement: String) -> LaunchPlan {
        LaunchPlan(helper: helper, stagingDirectory: root.appendingPathComponent("staging").path,
                   stagedName: "pulsed", requirement: requirement)
    }

    func testASignedHelperIsCopiedCheckedAndReturned() throws {
        let staged = try Launcher.prepare(plan(helper: try helperCopy(), requirement: appleRequirement))
        XCTAssertEqual(staged, root.appendingPathComponent("staging/pulsed").path)
        XCTAssertEqual(FileManager.default.contents(atPath: staged), FileManager.default.contents(atPath: "/bin/ls"))
        var info = stat()
        XCTAssertEqual(lstat(root.appendingPathComponent("staging").path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700, "the staging directory is private")
        XCTAssertEqual(lstat(staged, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
    }

    func testAHelperSignedByAnotherCertificateIsRefusedAndNotLeftBehind() throws {
        XCTAssertThrowsError(try Launcher.prepare(plan(helper: try helperCopy(), requirement: pulseRequirement))) { error in
            XCTAssertEqual((error as? LaunchRefusal)?.status, OSStatus(errSecCSReqFailed))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("staging/pulsed").path))
    }

    func testACorruptedHelperIsRefused() throws {
        // A thin copy: in a universal /bin/ls (CI runners) the middle byte can fall in
        // the padding between slices, which no signature covers.
        let helper = root.appendingPathComponent("pulsed-thin").path
        var thinned = false
        for arch in ["arm64e", "arm64", "x86_64"] where !thinned {
            let lipo = Process()
            lipo.executableURL = URL(fileURLWithPath: "/usr/bin/lipo")
            lipo.arguments = ["/bin/ls", "-thin", arch, "-output", helper]
            try lipo.run()
            lipo.waitUntilExit()
            thinned = lipo.terminationStatus == 0
        }
        if !thinned { try FileManager.default.copyItem(atPath: "/bin/ls", toPath: helper) }
        XCTAssertNoThrow(try Launcher.prepare(plan(helper: helper, requirement: appleRequirement)), "the untouched thin copy is accepted")
        try? FileManager.default.removeItem(atPath: root.appendingPathComponent("staging/pulsed").path)
        var data = try XCTUnwrap(FileManager.default.contents(atPath: helper))
        // A byte in the middle of the code: its page hash no longer matches.
        data[data.count / 3] ^= 0xFF
        try data.write(to: URL(fileURLWithPath: helper))
        XCTAssertThrowsError(try Launcher.prepare(plan(helper: helper, requirement: appleRequirement))) { error in
            let status = (error as? LaunchRefusal)?.status
            XCTAssertNotNil(status)
            XCTAssertNotEqual(status, errSecSuccess)
        }
    }

    func testTheBuildPlaceholderRefusesEverything() throws {
        XCTAssertThrowsError(try Launcher.prepare(plan(helper: try helperCopy(), requirement: "PINNED_REQUIREMENT_PLACEHOLDER"))) { error in
            XCTAssertTrue(String(describing: error).contains("build-launcher.sh"))
        }
    }

    func testAnUnsignedHelperIsRefused() throws {
        let helper = root.appendingPathComponent("script").path
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: URL(fileURLWithPath: helper))
        XCTAssertThrowsError(try Launcher.prepare(plan(helper: helper, requirement: appleRequirement)))
    }

    func testALinkInPlaceOfTheHelperIsRefused() throws {
        let link = root.appendingPathComponent("link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: try helperCopy())
        XCTAssertThrowsError(try Launcher.prepare(plan(helper: link, requirement: appleRequirement)))
    }

    func testAStagingDirectoryOthersCanReadOrWriteIsRefused() throws {
        let staging = root.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        XCTAssertThrowsError(try Launcher.prepare(plan(helper: try helperCopy(), requirement: appleRequirement)))
    }

    func testALinkInPlaceOfTheStagingDirectoryIsRefused() throws {
        let elsewhere = root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("staging"), withDestinationURL: elsewhere)
        XCTAssertThrowsError(try Launcher.prepare(plan(helper: try helperCopy(), requirement: appleRequirement)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("pulsed").path))
    }

    func testAStagingDirectoryOwnedBySomeoneElseIsRefused() throws {
        XCTAssertThrowsError(try Launcher.prepareStagingDirectory(root.appendingPathComponent("staging").path, owner: geteuid() + 1))
    }

    func testAWritableParentIsRefused() throws {
        let parent = root.appendingPathComponent("open")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: parent.path)
        XCTAssertThrowsError(try Launcher.prepareStagingDirectory(parent.appendingPathComponent("staging").path, owner: geteuid()))
    }

    func testAMissingParentIsCreated() throws {
        let staging = root.appendingPathComponent("PrivilegedHelperTools/staging").path
        try Launcher.prepareStagingDirectory(staging, owner: geteuid())
        var info = stat()
        XCTAssertEqual(lstat(root.appendingPathComponent("PrivilegedHelperTools").path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o755)
    }

    func testAPreviousCopyIsReplaced() throws {
        let staging = root.appendingPathComponent("staging")
        try Launcher.prepareStagingDirectory(staging.path, owner: geteuid())
        try Data("old".utf8).write(to: staging.appendingPathComponent("pulsed"))
        let staged = try Launcher.prepare(plan(helper: try helperCopy(), requirement: appleRequirement))
        XCTAssertEqual(FileManager.default.contents(atPath: staged), FileManager.default.contents(atPath: "/bin/ls"))
    }
}
