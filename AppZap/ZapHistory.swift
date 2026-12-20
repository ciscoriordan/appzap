import Foundation

struct ZapHistoryEntry: Identifiable, Codable, Sendable {
    let id: UUID
    let date: Date
    let appName: String
    let bundleIdentifier: String?
    var items: [Item]

    init(app: InstalledApp, items: [ReviewItem]) {
        id = UUID()
        date = Date()
        appName = app.name
        bundleIdentifier = app.bundleIdentifier
        self.items = items.map(Item.init)
    }

    struct Item: Identifiable, Codable, Sendable {
        enum Outcome: String, Codable, Sendable {
            // awaitingFinder: AppZap could not move the app (root could not, the administrator step
            // could not run, or macOS refused AppZap), and asked the user to move it in Finder.
            // movedInFinder: Finder moved the app to the Trash, or deleted it, while AppZap waited.
            // alreadyInTrash: the app was in the Trash before the zap started.
            // interrupted: AppZap stopped while it waited for Finder.
            // forgotten: macOS removed an installer receipt from its records (pkgutil --forget).
            case queued, moving, moved, failed, skipped, awaitingFinder, movedInFinder, alreadyInTrash, interrupted
            case forgotten

            // An administrator step moved the item, or removed the receipt, before a Finder handoff.
            var isDone: Bool { self == .moved || self == .forgotten }

            var label: String {
                switch self {
                case .queued, .skipped: "Not attempted"
                case .moving: "Move unconfirmed"
                case .moved: "Moved to Trash"
                case .failed: "Move failed"
                case .awaitingFinder: "Waiting for Finder"
                case .movedInFinder: "Moved by Finder"
                case .alreadyInTrash: "Already in Trash"
                case .interrupted: "Interrupted"
                case .forgotten: "Removed from installer records"
                }
            }

            var isUnresolved: Bool {
                self == .failed || self == .moving || self == .awaitingFinder || self == .interrupted
            }
        }

        var id: String { originalPath }

        let originalPath: String
        let kind: ReviewItem.Kind
        let match: ReviewItem.Match
        var outcome: Outcome = .queued
        var trashPath: String?
        var trashStamp: FileStamp?
        var errorMessage: String?

        init(_ item: ReviewItem) {
            originalPath = item.url.path
            kind = item.kind
            match = item.match
        }

        var filename: String { (originalPath as NSString).lastPathComponent }
    }
}

struct ZapHistory: Sendable {
    struct Snapshot: Sendable {
        var entries: [ZapHistoryEntry] = []
        var unreadableCount = 0
    }

    private static let supportDirectoryName = "com.motomatic.AppZap"
    static let supportPath = "Application Support/" + supportDirectoryName
    private let directory: URL

    init(directory: URL? = nil) {
        self.directory = directory ?? URL.applicationSupportDirectory
            .appending(path: Self.supportDirectoryName + "/History", directoryHint: .isDirectory)
    }

    func save(_ entry: ZapHistoryEntry) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let url = directory.appending(path: entry.id.uuidString + ".json", directoryHint: .notDirectory)
        try encoder.encode(entry).write(to: url, options: .atomic)
    }

    // Ends zaps that were still waiting for Finder when AppZap stopped, for example after a crash.
    // AppZap records a cancel when it quits normally. Returns whether any entry changed.
    @discardableResult
    func resolveInterruptedHandoffs() -> Bool {
        guard let snapshot = try? load() else { return false }
        var changed = false
        for var entry in snapshot.entries {
            guard let index = entry.items.firstIndex(where: { $0.outcome == .awaitingFinder }) else { continue }
            let stillThere = FileManager.default.fileExists(atPath: entry.items[index].originalPath)
            entry.items[index].outcome = .interrupted
            entry.items[index].errorMessage = stillThere
                ? "AppZap stopped while it waited for Finder. The app is still in its folder."
                : "AppZap stopped while it waited for Finder. The app has left its folder."
            for later in entry.items.indices.dropFirst(index + 1) where entry.items[later].outcome == .queued {
                entry.items[later].outcome = .skipped
            }
            if (try? save(entry)) != nil { changed = true }
        }
        return changed
    }

    func load() throws -> Snapshot {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return Snapshot()
        }

        let decoder = JSONDecoder()
        var snapshot = Snapshot()
        for url in files where url.pathExtension == "json" {
            if let entry = try? decoder.decode(ZapHistoryEntry.self, from: Data(contentsOf: url)) {
                snapshot.entries.append(entry)
            } else {
                snapshot.unreadableCount += 1
            }
        }
        snapshot.entries.sort { $0.date > $1.date }
        return snapshot
    }
}
