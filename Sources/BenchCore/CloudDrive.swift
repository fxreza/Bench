import Foundation

/// Where Bench keeps its files in iCloud Drive.
///
/// Everything the app mirrors into the cloud lives under one folder,
/// `~/Library/Mobile Documents/com~apple~CloudDocs/Bench/` by default, with
/// one subfolder per thing that syncs:
///
/// ```
/// Bench/
///   Klip/        clipboard history (Klip's `CloudDriveSync`)
///   Settings/    every module's preferences (`SettingsSync`)
/// ```
///
/// No CloudKit, no entitlements, no sandbox: the container is a plain folder
/// that macOS keeps in sync, so the app only ever reads and writes files.
///
/// `BENCH_CLOUD_ROOT` replaces the container with any directory (created on
/// demand), so two locally built instances can share one stand-in without
/// touching the real iCloud Drive.
///
/// The `Bench` folder can sit in any folder of iCloud Drive (Settings >
/// General > iCloud Sync > Change): `parentFolder` is that folder's path
/// relative to the container, `""` for the top level. It is a per-Mac
/// choice (never synced: the synced settings themselves live in the folder
/// it points to), so every Mac is pointed at the same place by hand.
public enum CloudDrive {
    /// The folder that holds everything of Bench's.
    public static let folderName = "Bench"

    /// Defaults key of `parentFolder`. Excluded from settings sync.
    public static let parentFolderKey = "bench.cloudDrive.parentFolder"

    /// The folder inside the container that holds `Bench/`, as a relative
    /// path such as `Backups/Mac`; `""` (the default) is the top level.
    public static func parentFolder(_ defaults: UserDefaults = BenchDefaults.standard) -> String {
        normalizedParent(defaults.string(forKey: parentFolderKey) ?? "") ?? ""
    }

    /// `path` with empty, `.` and surrounding-slash parts removed, or `nil`
    /// when it tries to leave the container (`..`) or names a hidden folder.
    public static func normalizedParent(_ path: String) -> String? {
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
            if part == "." { continue }
            if part == ".." || part.hasPrefix(".") { return nil }
            parts.append(part)
        }
        return parts.joined(separator: "/")
    }

    /// `<container>/<parent>`.
    public static func parentURL(_ parent: String, in container: URL) -> URL {
        parent.isEmpty ? container : container.appendingPathComponent(parent, isDirectory: true)
    }

    /// `<container>/<parent>/Bench`.
    public static func benchRoot(in container: URL, parent: String) -> URL {
        parentURL(parent, in: container).appendingPathComponent(folderName, isDirectory: true)
    }

    /// How the Bench folder is shown to the user: `iCloud Drive › Backups › Bench`,
    /// with `sub` (e.g. `Klip`) appended when given.
    public static func displayPath(parent: String = parentFolder(), sub: String? = nil) -> String {
        var parts = ["iCloud Drive"]
        if !parent.isEmpty { parts += parent.split(separator: "/").map(String.init) }
        parts.append(folderName)
        if let sub { parts.append(sub) }
        return parts.joined(separator: " › ")
    }

    /// The folder picked in an open panel as a parent path relative to
    /// `container`, or `nil` when it is not inside iCloud Drive. Symlinks
    /// and `/private` prefixes are resolved on both sides first.
    public static func relativeParent(of picked: URL, container: URL) -> String? {
        let base = container.resolvingSymlinksInPath().standardizedFileURL.path
        let path = picked.resolvingSymlinksInPath().standardizedFileURL.path
        if path == base { return "" }
        let prefix = base.hasSuffix("/") ? base : base + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return normalizedParent(String(path.dropFirst(prefix.count)))
    }

    /// Why `newParent` cannot hold the Bench folder that now sits in
    /// `currentParent`, or `nil` when it can.
    public static func problem(movingFrom currentParent: String, to newParent: String) -> String? {
        let current = currentParent.isEmpty ? folderName : currentParent + "/" + folderName
        if newParent == current || newParent.hasPrefix(current + "/") {
            return "Choose a folder outside the Bench folder itself."
        }
        return nil
    }

    /// What `relocate` did.
    public enum RelocationOutcome: Equatable, Sendable {
        /// The existing Bench folder was moved to the new place.
        case moved
        /// A Bench folder was already there (another Mac moved it first) and
        /// is now used. `leftover` is a Bench folder still at the old place.
        case adopted(leftover: URL?)
        /// Nothing existed yet at either place; the new place is used.
        case switched
    }

    public enum RelocationError: LocalizedError {
        case notAFolder(URL)
        case insideItself

        public var errorDescription: String? {
            switch self {
            case .notAFolder(let url): return "\(url.lastPathComponent) in that folder is a file, not a folder."
            case .insideItself: return "Choose a folder outside the Bench folder itself."
            }
        }
    }

    /// Moves `<container>/<from>/Bench` to `<container>/<to>/Bench`.
    ///
    /// A rename inside the container keeps every file, downloaded or not,
    /// and iCloud propagates it to the other Macs, so nothing is copied.
    /// When a Bench folder is already at the destination it is adopted and
    /// the old one is left where it is. Does not touch any setting: the
    /// caller records the new parent only when this returns.
    public static func relocate(from oldParent: String, to newParent: String, in container: URL) throws -> RelocationOutcome {
        if problem(movingFrom: oldParent, to: newParent) != nil { throw RelocationError.insideItself }
        let fm = FileManager.default
        let source = benchRoot(in: container, parent: oldParent)
        let destination = benchRoot(in: container, parent: newParent)
        var isDirectory: ObjCBool = false
        let sourceExists = fm.fileExists(atPath: source.path, isDirectory: &isDirectory) && isDirectory.boolValue

        if fm.fileExists(atPath: destination.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw RelocationError.notAFolder(destination) }
            return .adopted(leftover: sourceExists ? source : nil)
        }
        guard sourceExists else { return .switched }

        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        var coordinatorError: NSError?
        var moveError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: source, options: .forMoving,
            writingItemAt: destination, options: .forReplacing,
            error: &coordinatorError
        ) { from, to in
            do {
                try fm.moveItem(at: from, to: to)
            } catch {
                moveError = error
            }
        }
        if let error = coordinatorError ?? moveError { throw error }
        NSLog("[CloudDrive] Moved \(source.path) to \(destination.path)")
        return .moved
    }

    /// The iCloud Drive container (or, under `BENCH_CLOUD_ROOT`, a stand-in).
    /// `nil` when iCloud Drive is not set up on this Mac.
    public static var containerRoot: URL? {
        if let override = ProcessInfo.processInfo.environment["BENCH_CLOUD_ROOT"], !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// `<container>/<parentFolder>/Bench`.
    public static func benchRoot(in container: URL) -> URL {
        benchRoot(in: container, parent: parentFolder())
    }

    /// `<container>/<parentFolder>/Bench/<name>`, e.g. `Bench/Klip` or `Bench/Settings`.
    public static func folder(named name: String, in container: URL) -> URL {
        benchRoot(in: container).appendingPathComponent(name, isDirectory: true)
    }

    /// True only when the container is actually on disk: iCloud Drive can be
    /// switched off in System Settings while the app is running.
    public static var isAvailable: Bool {
        guard let root = containerRoot else { return false }
        return FileManager.default.fileExists(atPath: root.path)
    }

    /// Why sync cannot be turned on, or `nil` when it can.
    public static var unavailableReason: String? {
        isAvailable ? nil : "Sign in to iCloud and enable iCloud Drive in System Settings."
    }

    /// One-time move of a folder that used to sit at the top of iCloud Drive
    /// into `Bench/`: Klip's history synced to `iCloud Drive/Klip` before the
    /// app grew the shared folder.
    ///
    /// Moves `<container>/<name>` to `<container>/Bench/<name>` when the old
    /// folder exists and the new one does not. A rename inside the container
    /// keeps every file's contents, downloaded or not, and iCloud propagates
    /// the rename to the other Macs, so the folder is never copied and never
    /// duplicated. Returns true when a move happened.
    @discardableResult
    public static func migrateLegacyFolder(named name: String, in container: URL) -> Bool {
        let fm = FileManager.default
        let legacy = container.appendingPathComponent(name, isDirectory: true)
        let destination = folder(named: name, in: container)
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: legacy.path, isDirectory: &isDirectory), isDirectory.boolValue else { return false }
        guard !fm.fileExists(atPath: destination.path) else { return false }
        do {
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            var coordinatorError: NSError?
            var moveError: Error?
            NSFileCoordinator(filePresenter: nil).coordinate(
                writingItemAt: legacy, options: .forMoving,
                writingItemAt: destination, options: .forReplacing,
                error: &coordinatorError
            ) { source, target in
                do {
                    try fm.moveItem(at: source, to: target)
                } catch {
                    moveError = error
                }
            }
            if let error = coordinatorError ?? moveError { throw error }
            NSLog("[CloudDrive] Moved iCloud Drive/\(name) into iCloud Drive/\(folderName)/\(name)")
            return true
        } catch {
            NSLog("[CloudDrive] Could not move iCloud Drive/\(name) into \(folderName)/: \(error)")
            return false
        }
    }
}
