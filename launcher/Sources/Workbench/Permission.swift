import AppKit
import Foundation

/// Handles the cases where Workbench (running as you) isn't allowed to replace or delete an app:
/// - The app belongs to another user (apps installed from a .pkg are owned by root), or macOS's App
///   Management protection refuses. App Management blocks even commands run with an administrator's
///   password, but not Finder, so Workbench has Finder move the old app to the Bin. The new copy
///   belongs to you, so later updates won't need a password.
/// - You can't write to the folder itself (standard accounts and /Applications). Workbench asks for an
///   administrator password with the standard macOS dialog and runs a fixed command for that one app.
/// - If macOS still refuses ("Operation not permitted"), Workbench points you to System Settings.
enum Permission {
    enum Kind { case needsAdmin, blockedByMacOS, other }

    static let appManagementSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!

    static func kind(of error: Error) -> Kind {
        if case Installer.Failure.command(let message) = error {
            if message.contains("Permission denied") { return .needsAdmin }
            if message.contains("Operation not permitted") { return .blockedByMacOS }
            return .other
        }
        let ns = error as NSError
        let posix: Int? = ns.domain == NSPOSIXErrorDomain ? ns.code
            : (ns.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? $0.code : nil }
        switch posix {
        case Int(EACCES): return .needsAdmin
        case Int(EPERM): return .blockedByMacOS
        default:
            // Foundation sometimes reports a plain "no permission" without the POSIX reason.
            if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteNoPermissionError { return .needsAdmin }
            return .other
        }
    }

    /// Replace `destination` with `source` as administrator. Restores the old app if anything fails.
    static func replaceAsAdmin(source: URL, destination: URL, previous: URL, appName: String, folder: URL) throws {
        let d = q(destination.path), p = q(previous.path), s = q(source.path)
        let owner = "\(getuid()):\(getgid())"
        let script = """
        /bin/rm -rf \(p); \
        if [ -e \(d) ]; then /bin/mv \(d) \(p) || exit 1; fi; \
        if /usr/bin/ditto \(s) \(d); then \
        /usr/sbin/chown -R \(owner) \(d); /usr/bin/xattr -dr com.apple.quarantine \(d) 2>/dev/null; /bin/rm -rf \(p); exit 0; \
        else /bin/rm -rf \(d); if [ -e \(p) ]; then /bin/mv \(p) \(d); fi; exit 1; fi
        """
        try runAsAdmin(script, prompt: "Workbench needs your password to update \(appName) in \(folder.path).", appName: appName)
    }

    /// Moves an app to the Bin, with Finder's help if Workbench isn't allowed to.
    static func moveToBin(_ url: URL, appName: String) throws {
        if !belongsToAnotherUser(url) {
            do { try FileManager.default.trashItem(at: url, resultingItemURL: nil); return }
            catch where kind(of: error) == .other { throw error }
            catch {}
        }
        try trashWithFinder(url, appName: appName)
    }

    // MARK: Finder

    /// True when `url` belongs to someone else (root, for apps installed from a .pkg or the App Store).
    static func belongsToAnotherUser(_ url: URL) -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["WORKBENCH_TEST_FORCE_FINDER"] == "1" { return true }
        #endif
        var s = stat()
        return lstat(url.path, &s) == 0 && s.st_uid != getuid()
    }

    static func exists(_ url: URL) -> Bool { var s = stat(); return lstat(url.path, &s) == 0 }

    /// Has Finder move one app to the Bin. Finder shows its own password prompt when one is needed.
    /// Returns where the app went, if Finder said. Success means the app is really gone.
    @discardableResult
    static func trashWithFinder(_ url: URL, appName: String) throws -> URL? {
        // The path is passed as an argument and named by text, so odd characters are safe and macOS doesn't
        // check Workbench's own right to change the app.
        let out = try finder(["on run argv",
                              "set p to (POSIX file (item 1 of argv)) as text",
                              "with timeout of 900 seconds",
                              "tell application \"Finder\" to return URL of (delete item p)",
                              "end timeout",
                              "end run"], [url.path], appName: appName)
        guard !exists(url) else { throw Installer.Failure.command("Finder couldn't move \(appName) to the Bin.") }
        return URL(string: out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Moves an app Finder put in the Bin back to where it was.
    static func putBackWithFinder(_ item: URL, to destination: URL, appName: String) throws {
        // Finder renames an app whose name is already taken in the Bin, so give it its own name back afterwards.
        let returned = destination.deletingLastPathComponent().appendingPathComponent(item.lastPathComponent)
        guard !exists(destination), !exists(returned) else {
            throw Installer.Failure.command("\(appName)'s previous version is in the Bin.")
        }
        try finder(["on run argv",
                    "set a to (POSIX file (item 1 of argv)) as text",
                    "set b to (POSIX file (item 2 of argv)) as text",
                    "with timeout of 900 seconds",
                    "tell application \"Finder\" to move item a to folder b",
                    "end timeout",
                    "end run"], [item.path, destination.deletingLastPathComponent().path], appName: appName)
        if returned.path != destination.path { try FileManager.default.moveItem(at: returned, to: destination) }
    }

    @discardableResult
    private static func finder(_ lines: [String], _ args: [String], appName: String) throws -> String {
        do {
            return try Installer.run("/usr/bin/osascript", lines.flatMap { ["-e", $0] } + args)
        } catch Installer.Failure.command(let message) where message.contains("(-128)") {
            throw Installer.Failure.cancelled(appName)
        } catch Installer.Failure.command(let message) where message.contains("(-1743)") {
            throw Installer.Failure.finderNotAllowed(appName)
        }
    }

    /// Runs a fixed shell command with administrator rights through the standard macOS password dialog.
    private static func runAsAdmin(_ script: String, prompt: String, appName: String) throws {
        #if DEBUG
        // Tests: run the exact same command without elevation, so the logic can be checked unattended.
        if ProcessInfo.processInfo.environment["WORKBENCH_TEST_ADMIN_AS_USER"] == "1" {
            print("[admin] \(prompt)"); fflush(stdout)
            try Installer.run("/bin/sh", ["-c", script]); return
        }
        #endif
        let apple = appleScript(script, prompt: prompt)
        do {
            try Installer.run("/usr/bin/osascript", ["-e", apple])
        } catch Installer.Failure.command(let message) where message.contains("-128") || message.localizedCaseInsensitiveContains("cancel") {
            throw Installer.Failure.cancelled(appName)
        }
    }

    static func appleScript(_ script: String, prompt: String) -> String {
        "do shell script \"\(escapeAppleScript(script))\" with prompt \"\(escapeAppleScript(prompt))\" with administrator privileges"
    }

    #if DEBUG
    /// The exact AppleScript a replace would run, for syntax checks in tests.
    static func debugReplaceAppleScript(source: URL, destination: URL, previous: URL) -> String {
        let d = q(destination.path), p = q(previous.path), s = q(source.path)
        return appleScript("/bin/rm -rf \(p); /bin/mv \(d) \(p); /usr/bin/ditto \(s) \(d)", prompt: "Workbench needs your password to update Glint's \"test\" in /Applications.")
    }
    #endif

    /// Single-quotes a path for /bin/sh.
    static func q(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private static func escapeAppleScript(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
