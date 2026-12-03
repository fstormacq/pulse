import Darwin
import Foundation
import Security

// The stable launcher's logic (see Sources/pulse-launcher). No dependency beyond
// the system: scripts/signing/build-launcher.sh compiles this file, with the
// launcher's own, into the committed binary that never changes between releases.

/// Where the launcher takes `pulsed` from, where it puts the checked copy, and
/// what that copy must satisfy.
public struct LaunchPlan: Equatable, Sendable {
    /// `pulsed` inside the app bundle (writable by the user who owns the app).
    public var helper: String
    /// A directory only the launcher's user (root) can write: the copy is checked
    /// there, then run, so nobody can swap it between the check and the launch.
    public var stagingDirectory: String
    public var stagedName: String
    /// A code signing requirement: `identifier "…" and certificate leaf = H"…"`.
    public var requirement: String

    public init(helper: String, stagingDirectory: String, stagedName: String, requirement: String) {
        self.helper = helper
        self.stagingDirectory = stagingDirectory
        self.stagedName = stagedName
        self.requirement = requirement
    }

    public var stagedPath: String { "\(stagingDirectory)/\(stagedName)" }
}

/// Why the launcher refused to run `pulsed`.
public struct LaunchRefusal: Error, Equatable, CustomStringConvertible {
    public var description: String
    /// The Security framework's status, for a failed signature check.
    public var status: OSStatus?

    public init(_ description: String, status: OSStatus? = nil) {
        self.description = description
        self.status = status
    }
}

public enum Launcher {
    /// Copies the helper into the staging directory, checks the copy, and
    /// returns its path, ready for `execv`. Throws, leaving no copy, otherwise.
    public static func prepare(_ plan: LaunchPlan, owner: uid_t = geteuid()) throws -> String {
        try prepareStagingDirectory(plan.stagingDirectory, owner: owner)
        let staged = try stage(helper: plan.helper, at: plan.stagedPath)
        do {
            try check(staged, requirement: plan.requirement)
        } catch {
            unlink(staged)
            throw error
        }
        return staged
    }

    /// Creates the staging directory (0700), or accepts an existing one only if
    /// it is a real directory owned by `owner` that nobody else can write. Its
    /// parent must be a directory owned by `owner` or root, not writable by others;
    /// a missing parent is created (0755).
    public static func prepareStagingDirectory(_ path: String, owner: uid_t) throws {
        let parent = (path as NSString).deletingLastPathComponent
        var info = stat()
        if lstat(parent, &info) != 0 {
            guard errno == ENOENT, mkdir(parent, 0o755) == 0, lstat(parent, &info) == 0 else {
                throw LaunchRefusal("\(parent): \(String(cString: strerror(errno)))")
            }
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == owner || info.st_uid == 0, info.st_mode & 0o022 == 0 else {
            throw LaunchRefusal("\(parent) must be a directory owned by root that only its owner can write")
        }
        if mkdir(path, 0o700) != 0, errno != EEXIST {
            throw LaunchRefusal("mkdir \(path): \(String(cString: strerror(errno)))")
        }
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == owner, info.st_mode & 0o077 == 0 else {
            throw LaunchRefusal("\(path) is not a 0700 directory owned by uid \(owner)")
        }
    }

    /// Copies `helper` (a regular file, not a link) to `destination`, replacing it.
    public static func stage(helper: String, at destination: String) throws -> String {
        unlink(destination)
        let source = open(helper, O_RDONLY | O_NOFOLLOW)
        guard source >= 0 else { throw LaunchRefusal("open \(helper): \(String(cString: strerror(errno)))") }
        defer { close(source) }
        var info = stat()
        guard fstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw LaunchRefusal("\(helper) is not a regular file")
        }
        let target = open(destination, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o700)
        guard target >= 0 else { throw LaunchRefusal("create \(destination): \(String(cString: strerror(errno)))") }
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = read(source, &buffer, buffer.count)
            if count == 0 { break }
            guard count > 0, write(target, buffer, count) == count else {
                let message = String(cString: strerror(errno))
                close(target)
                unlink(destination)
                throw LaunchRefusal("copy to \(destination): \(message)")
            }
        }
        fsync(target)
        close(target)
        return destination
    }

    /// Strict validation of the file at `path` (every architecture) against `requirement`.
    public static func check(_ path: String, requirement: String) throws {
        var code: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code)
        guard status == errSecSuccess, let code else {
            throw LaunchRefusal("cannot read the signature of \(path): \(message(status))", status: status)
        }
        var compiled: SecRequirement?
        status = SecRequirementCreateWithString(requirement as CFString, [], &compiled)
        guard status == errSecSuccess, let compiled else {
            throw LaunchRefusal("this launcher has no valid pinned requirement (\(requirement)); build it with scripts/signing/build-launcher.sh",
                                status: status)
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        status = SecStaticCodeCheckValidity(code, flags, compiled)
        guard status == errSecSuccess else {
            throw LaunchRefusal("\(path) does not satisfy \(requirement): \(status) \(message(status))", status: status)
        }
    }

    static func message(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
    }
}
