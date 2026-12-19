import Foundation
import Combine

public extension Notification.Name {
    /// Posted on the main actor just before the Bench folder in iCloud Drive
    /// moves. Every sync service stops writing into it.
    static let benchCloudFolderWillChange = Notification.Name("bench.cloudFolderWillChange")

    /// Posted on the main actor after the move finished or failed. Every sync
    /// service starts again (if it is switched on) at `CloudDrive.benchRoot`.
    static let benchCloudFolderDidChange = Notification.Name("bench.cloudFolderDidChange")
}

/// Where the Bench folder sits in iCloud Drive, and the one way to change it.
/// Settings > General shows and changes it; Klip's Sync tab shows it.
///
/// Changing it stops every sync (`.benchCloudFolderWillChange`), moves the
/// folder with `CloudDrive.relocate`, records the new place only when that
/// worked, and starts the syncs again (`.benchCloudFolderDidChange`).
@MainActor
public final class CloudDriveLocation: ObservableObject {
    public static let shared = CloudDriveLocation()

    /// The folder holding `Bench/`, relative to iCloud Drive; `""` is the top.
    @Published public private(set) var parent: String
    @Published public private(set) var isMoving = false
    /// What the last change did, for a caption under the row.
    @Published public private(set) var note: String?
    /// Why the last change failed.
    @Published public private(set) var error: String?

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = BenchDefaults.standard) {
        self.defaults = defaults
        self.parent = CloudDrive.parentFolder(defaults)
    }

    /// `iCloud Drive › Backups › Bench`, with `sub` appended when given.
    public func displayPath(sub: String? = nil) -> String {
        CloudDrive.displayPath(parent: parent, sub: sub)
    }

    /// The folder an open panel should start in: the current parent.
    public var parentURL: URL? {
        CloudDrive.containerRoot.map { CloudDrive.parentURL(parent, in: $0) }
    }

    /// Moves the Bench folder into the folder the user picked.
    public func change(toPicked picked: URL) {
        guard let container = CloudDrive.containerRoot else {
            fail(CloudDrive.unavailableReason ?? "iCloud Drive is not available on this Mac.")
            return
        }
        guard let newParent = CloudDrive.relativeParent(of: picked, container: container) else {
            fail("Choose a folder inside iCloud Drive.")
            return
        }
        change(to: newParent)
    }

    /// Moves the Bench folder back to the top level of iCloud Drive.
    public func resetToDefault() {
        change(to: "")
    }

    public func change(to rawParent: String) {
        guard !isMoving else { return }
        guard let newParent = CloudDrive.normalizedParent(rawParent) else {
            fail("That folder cannot hold the Bench folder.")
            return
        }
        guard newParent != parent else { return }
        if let problem = CloudDrive.problem(movingFrom: parent, to: newParent) {
            fail(problem)
            return
        }
        guard let container = CloudDrive.containerRoot else {
            fail(CloudDrive.unavailableReason ?? "iCloud Drive is not available on this Mac.")
            return
        }

        let oldParent = parent
        isMoving = true
        error = nil
        note = nil
        NotificationCenter.default.post(name: .benchCloudFolderWillChange, object: self)
        SettingsSync.shared.stop()

        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try CloudDrive.relocate(from: oldParent, to: newParent, in: container) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.finish(result, newParent: newParent)
                }
            }
        }
    }

    private func finish(_ result: Result<CloudDrive.RelocationOutcome, Error>, newParent: String) {
        switch result {
        case .success(let outcome):
            if newParent.isEmpty {
                defaults.removeObject(forKey: CloudDrive.parentFolderKey)
            } else {
                defaults.set(newParent, forKey: CloudDrive.parentFolderKey)
            }
            parent = newParent
            switch outcome {
            case .moved:
                note = "Moved to \(displayPath())."
            case .switched:
                note = "Bench will use \(displayPath())."
            case .adopted(let leftover):
                if leftover != nil {
                    note = "A Bench folder was already there, so Bench now uses it. The old one was left in place; delete it in Finder once your other Macs use the new place."
                } else {
                    note = "A Bench folder was already there, so Bench now uses it."
                }
            }
        case .failure(let failure):
            error = "Could not move the Bench folder: \(failure.localizedDescription)"
        }
        isMoving = false
        NotificationCenter.default.post(name: .benchCloudFolderDidChange, object: self)
        SettingsSync.shared.restartIfEnabled()
    }

    private func fail(_ message: String) {
        note = nil
        error = message
    }
}
