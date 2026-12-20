import Foundation

@main
enum ScannerChecks {
    // No check may reach the real password dialog. A refused administrator move sends the app to Finder.
    static let refusingAdmin = AdminMove(run: { _ in .failed("Administrator moves are off in this check.") })

    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "AppZap-Checks-" + UUID().uuidString, directoryHint: .isDirectory)
        let identifier = "test.appzap.fixture"
        let group = "group.test.appzap.fixture"
        let home = root.appending(path: "Home", directoryHint: .isDirectory)
        let library = home.appending(path: "Library", directoryHint: .isDirectory)
        let app = home.appending(path: "Applications/Studio/Fixture.app", directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        try writeApp(app, identifier: identifier)
        try signApp(app, group: group, in: root)
        let preference = library.appending(path: "Preferences/" + identifier + ".plist")
        let matchingHost = library.appending(path: "Preferences/ByHost/" + identifier + "." + UUID().uuidString + ".plist")
        let otherHost = library.appending(path: "Preferences/ByHost/" + identifier + ".helper." + UUID().uuidString + ".plist")
        let support = library.appending(path: "Application Support/" + identifier + "/support.txt")
        let byName = library.appending(path: "Application Support/Fixture/keep-by-default.txt")
        let shared = library.appending(path: "Group Containers/" + group + "/shared.txt")
        let elsewhere = root.appending(path: "keep.txt")
        let cacheLink = library.appending(path: "Caches/" + identifier)
        for file in [preference, matchingHost, otherHost, support, byName, shared, elsewhere] {
            try write(Data([1, 2, 3]), to: file)
        }
        try files.createDirectory(at: cacheLink.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createSymbolicLink(at: cacheLink, withDestinationURL: elsewhere)

        let scanner = UninstallScanner(home: home, ownBundle: root.appending(path: "AppZap.app"),
                                       systemLibrary: nil, receipts: nil)
        let history = ZapHistory(directory: root.appending(path: "History"))
        let emptyHistory = try history.load()
        try expect(emptyHistory.entries.isEmpty, "A fresh install starts with empty history")
        try expect(scanner.installedApps().contains { $0.url.path == app.path }, "Scans nested Applications folders")
        try expect(scanner.installedApps(in: []).isEmpty, "An empty folder list does not scan default locations")
        let appOnly = try scanner.scan(app, library: nil)
        try expect(appOnly.items.count == 1 && appOnly.items.first?.kind == .application,
                   "An app-only scan leaves ungranted Library files out of the review")
        let review = try scanner.scan(app)
        let byPath = Dictionary(uniqueKeysWithValues: review.items.map { ($0.url.path, $0) })
        try expect(review.app.bundleIdentifier == identifier, "Reads application metadata")
        try expect(byPath[preference.path]?.selectedByDefault == true, "Selects exact preferences")
        try expect(byPath[matchingHost.path]?.selectedByDefault == true, "Selects exact ByHost preferences")
        try expect(byPath[otherHost.path] == nil, "Leaves other bundle identifiers alone")
        try expect(byPath[support.deletingLastPathComponent().path]?.bytes == 3, "Measures directory contents")
        try expect(byPath[byName.deletingLastPathComponent().path]?.match == .name, "Labels name matches")
        try expect(byPath[byName.deletingLastPathComponent().path]?.selectedByDefault == false, "Leaves name matches unchecked")
        try expect(byPath[shared.deletingLastPathComponent().path]?.match == .sharedGroup, "Matches declared shared groups")
        try expect(byPath[shared.deletingLastPathComponent().path]?.selectedByDefault == false, "Leaves shared groups unchecked")
        try expect(byPath[cacheLink.path] == nil, "Skips symbolic links")

        try checkSystemItems(root: root, home: home, library: library)
        try checkAdminMoves(root: root)

        let ownScanner = UninstallScanner(home: home, ownBundle: app, systemLibrary: nil, receipts: nil)
        try expect((try? ownScanner.scan(app)) == nil, "Protects AppZap's running bundle")
        let nestedApp = app.appending(path: "Contents/Helpers/Nested.app", directoryHint: .isDirectory)
        try writeApp(nestedApp, identifier: identifier + ".nested")
        try expect((try? scanner.scan(nestedApp)) == nil, "Protects applications embedded in another app")
        let trashedApp = home.appending(path: ".Trash/Fixture.app", directoryHint: .isDirectory)
        try writeApp(trashedApp, identifier: identifier)
        try expect((try? scanner.scan(trashedApp)) == nil, "Leaves applications in the Trash alone")

        let original = root.appending(path: "Original.app")
        try files.moveItem(at: app, to: original)
        try writeApp(app, identifier: identifier)
        let rejected = AppTrash.move(Array(review.items.reversed()), app: review.app, trashFolder: nil, history: history, admin: refusingAdmin)
        try expect(rejected.moved.isEmpty, "Does not trash a replacement app")
        try expect(rejected.failures.first?.item.kind == .application, "Tries the application before related files")
        try expect(rejected.skipped.count == review.items.count - 1, "Leaves related files if the app move fails")
        try expect(files.fileExists(atPath: preference.path), "Preserves preferences after app failure")
        let failedEntry = try require(history.load().entries.first)
        try expect(failedEntry.appName == review.app.name, "Records the app associated with a zap")
        try expect(failedEntry.items.first?.originalPath == app.path, "Records the original application path")
        try expect(failedEntry.items.first?.outcome == .failed, "Records a failed application move")
        try expect(failedEntry.items.dropFirst().allSatisfy { $0.outcome == .skipped },
                   "Records that related files were skipped")

        let invalidHistoryPath = root.appending(path: "history-is-a-file")
        try write(Data([1]), to: invalidHistoryPath)
        let preferredItem = try require(byPath[preference.path])
        let blocked = AppTrash.move([preferredItem], app: review.app, trashFolder: nil,
                                    history: ZapHistory(directory: invalidHistoryPath), admin: refusingAdmin)
        try expect(blocked.historyError != nil && blocked.moved.isEmpty,
                   "Does not move files when it cannot record history")
        try expect(files.fileExists(atPath: preference.path), "Preserves files when history is unwritable")

        let originalPreference = root.appending(path: "keep-preference.plist")
        try files.moveItem(at: preference, to: originalPreference)
        try files.createSymbolicLink(at: preference, withDestinationURL: elsewhere)
        let replacedItem = AppTrash.move([preferredItem], app: review.app, trashFolder: nil, history: history, admin: refusingAdmin)
        try expect(replacedItem.moved.isEmpty && replacedItem.failures.count == 1, "Rejects changed related files")
        try expect(files.fileExists(atPath: elsewhere.path), "Preserves unrelated files")
        var interrupted = ZapHistoryEntry(app: review.app, items: [preferredItem])
        interrupted.items[0].outcome = .moving
        try history.save(interrupted)
        let stored = try history.load().entries.first
        try expect(stored?.id == interrupted.id && stored?.date == interrupted.date,
                   "Preserves the zap date and identifier")
        try expect(stored?.items.first?.outcome == .moving, "Leaves interrupted moves unconfirmed")

        try checkFinderHandoff(home: home, library: library, scanner: scanner, history: history)
        print("Scanner, Trash safety, administrator move, Finder handoff, and zap history checks passed.")
    }

    // A bundle folder that its owner cannot write cannot move to another folder, just like a root-owned
    // App Store app in /Applications. The checks use stand-in Trash folders instead of the user's Trash.
    private static func checkFinderHandoff(home: URL, library: URL, scanner: UninstallScanner,
                                           history: ZapHistory) throws {
        let files = FileManager.default
        let identifier = "test.appzap.locked"
        let applications = home.appending(path: "Applications", directoryHint: .isDirectory)
        let lockedApp = applications.appending(path: "Locked.app", directoryHint: .isDirectory)
        let preference = library.appending(path: "Preferences/" + identifier + ".plist")
        let support = library.appending(path: "Application Support/" + identifier + "/data.txt")
        let finderTrash = home.appending(path: "Finder Trash", directoryHint: .isDirectory)
        let checkTrash = home.appending(path: "Check Trash", directoryHint: .isDirectory)
        let elsewhere = home.appending(path: "Elsewhere", directoryHint: .isDirectory)
        try writeApp(lockedApp, identifier: identifier)
        try write(Data([4]), to: preference)
        try write(Data([5]), to: support)
        for folder in [finderTrash, checkTrash, elsewhere] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        func setMode(_ mode: Int, _ url: URL) throws {
            try files.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        try setMode(0o555, lockedApp)
        defer {
            try? setMode(0o755, applications)
            try? setMode(0o755, lockedApp)
        }
        // Like the real Trash, never collides with an earlier item of the same name.
        let mover: AppTrash.Mover = { url in
            let folder = checkTrash.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appending(path: url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
        // Finder asks for a password, then moves the bundle. A move within a volume keeps its inode.
        func finderMove(to destination: URL) throws {
            try setMode(0o755, lockedApp)
            try files.moveItem(at: lockedApp, to: destination)
        }
        func putBack(from location: URL) throws {
            try files.moveItem(at: location, to: lockedApp)
            try setMode(0o555, lockedApp)
        }
        func startHandoff(_ label: String) throws -> FinderHandoff {
            let result = AppTrash.move(selected, app: review.app, trashFolder: finderTrash, history: history, trash: mover, admin: refusingAdmin)
            try expect(result.moved.isEmpty && result.failures.isEmpty && result.skipped.isEmpty,
                       "Hands a denied application move to Finder (\(label))")
            return try require(result.handoff)
        }
        // Compares statuses by path, since a directory URL may or may not end in a slash.
        func label(_ status: FinderHandoff.Status) -> String {
            switch status {
            case .waiting: "waiting"
            case .replaced: "replaced"
            case .moved(let url): "moved " + (url?.path ?? "deleted")
            case .movedElsewhere(let url): "elsewhere " + (url?.path ?? "unknown")
            }
        }
        func entry(_ handoff: FinderHandoff) throws -> ZapHistoryEntry {
            try require(history.load().entries.first { $0.id == handoff.entry.id })
        }

        let review = try scanner.scan(lockedApp)
        let selected = review.items.filter(\.selectedByDefault)
        try expect(review.app.requiresAdministrator, "Flags apps that only an administrator can move")
        try expect(selected.count == 3, "Selects the locked app's exact related files")
        let unlockedReview = try scanner.scan(applications.appending(path: "Studio/Fixture.app"))
        try expect(!unlockedReview.app.requiresAdministrator, "Does not flag apps the user can move")
        let flaggedApp = applications.appending(path: "Flagged.app", directoryHint: .isDirectory)
        try writeApp(flaggedApp, identifier: "test.appzap.flagged")
        try files.setAttributes([.immutable: true], ofItemAtPath: flaggedApp.path)
        let flaggedReview = try scanner.scan(flaggedApp)
        try files.setAttributes([.immutable: false], ofItemAtPath: flaggedApp.path)
        try expect(!flaggedReview.app.requiresAdministrator,
                   "Does not ask for an administrator when the locked flag blocks the move")
        try expect(UninstallScanner.requiresAdministrator(at: URL(filePath: "/usr/bin")),
                   "Flags folders that only root can write")
        let sealedFolder = applications.appending(path: "Sealed", directoryHint: .isDirectory)
        let sealedApp = sealedFolder.appending(path: "Sealed.app", directoryHint: .isDirectory)
        try writeApp(sealedApp, identifier: "test.appzap.sealed")
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: sealedFolder.path)
        let sealedNeedsAdministrator = UninstallScanner.requiresAdministrator(at: sealedApp)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sealedFolder.path)
        try expect(sealedNeedsAdministrator, "Flags apps in a folder the user cannot write")
        let stickyFolder = applications.appending(path: "Sticky", directoryHint: .isDirectory)
        let stickyApp = stickyFolder.appending(path: "Sticky.app", directoryHint: .isDirectory)
        try writeApp(stickyApp, identifier: "test.appzap.sticky")
        try files.setAttributes([.posixPermissions: 0o1777], ofItemAtPath: stickyFolder.path)
        try expect(!UninstallScanner.requiresAdministrator(at: stickyApp),
                   "Does not flag the user's own app in a folder with the sticky bit")
        try expect(AppTrash.isPermissionDenied(CocoaError(.fileWriteNoPermission)), "Recognizes permission errors")
        try expect(!AppTrash.isPermissionDenied(UninstallError.changedItem), "Does not hand changed apps to Finder")

        // Cancel while the app is still in place.
        let canceled = try startHandoff("cancel")
        try expect(canceled.application.kind == .application && canceled.remaining.count == 2,
                   "Keeps the related files queued behind the application")
        try expect(canceled.tracker != nil, "Tracks the application while it waits for Finder")
        try expect(canceled.status == .waiting, "Waits while the application is in place")
        let waitingEntry = try entry(canceled)
        try expect(waitingEntry.items.first?.outcome == .awaitingFinder, "Records that the app is waiting for Finder")
        try expect(waitingEntry.items.dropFirst().allSatisfy { $0.outcome == .queued }, "Leaves related files queued")
        try setMode(0o000, applications)
        try expect(canceled.status == .waiting, "Keeps waiting when it cannot read the application's folder")
        try setMode(0o755, applications)
        try expect(AppTrash.cancel(canceled, history: history) == nil, "Records a canceled handoff")
        let canceledEntry = try entry(canceled)
        try expect(canceledEntry.items.first?.outcome == .failed && canceledEntry.items.first?.errorMessage != nil,
                   "Records the denied application move after a cancel")
        try expect(canceledEntry.items.dropFirst().allSatisfy { $0.outcome == .skipped },
                   "Records related files as skipped after a cancel")
        try expect(files.fileExists(atPath: lockedApp.path) && files.fileExists(atPath: preference.path),
                   "Leaves everything in place after a cancel")

        // A different app appears at the same path.
        let replaced = try startHandoff("replaced")
        let lockedOriginal = home.appending(path: "Locked original.app", directoryHint: .isDirectory)
        try finderMove(to: lockedOriginal)
        try writeApp(lockedApp, identifier: identifier)
        try expect(replaced.status == .replaced, "Notices an app replaced during the handoff")
        _ = AppTrash.cancel(replaced, reason: UninstallError.changedItem.localizedDescription, history: history)
        try files.removeItem(at: lockedApp)
        try putBack(from: lockedOriginal)

        // The app moves to another folder instead of the Trash, or is renamed in place.
        let wandered = try startHandoff("elsewhere")
        let movedAway = elsewhere.appending(path: "Locked.app", directoryHint: .isDirectory)
        try finderMove(to: movedAway)
        try expect(label(wandered.status) == "elsewhere " + AppTrash.realPath(movedAway), "Notices an app moved outside the Trash")
        let renamed = applications.appending(path: "Locked renamed.app", directoryHint: .isDirectory)
        try files.moveItem(at: movedAway, to: renamed)
        try expect(label(wandered.status) == "elsewhere " + AppTrash.realPath(renamed), "Notices an app renamed in its folder")
        _ = AppTrash.cancel(wandered, reason: UninstallError.movedOutsideTrash.localizedDescription, history: history)
        try expect(files.fileExists(atPath: preference.path), "Leaves related files when the app did not reach the Trash")
        let wanderedEntry = try entry(wandered)
        try expect(wanderedEntry.items.first?.outcome == .failed, "Records an app moved outside the Trash")
        try putBack(from: renamed)

        // Finder already moved the app when the user clicks Cancel.
        let late = try startHandoff("late cancel")
        let lateTrash = finderTrash.appending(path: "Locked late.app", directoryHint: .isDirectory)
        try finderMove(to: lateTrash)
        try expect(AppTrash.cancel(late, history: history) == nil, "Records a cancel after Finder moved the app")
        let lateEntry = try entry(late)
        try expect(lateEntry.items.first?.outcome == .movedInFinder && lateEntry.items.first?.trashPath == AppTrash.realPath(lateTrash),
                   "Records the Finder move instead of a failure when Finder finished first")
        try expect(lateEntry.items.dropFirst().allSatisfy { $0.outcome == .skipped }, "Skips related files after a cancel")
        try putBack(from: lateTrash)

        // Finder deletes the app immediately.
        let doomedApp = applications.appending(path: "Doomed.app", directoryHint: .isDirectory)
        try writeApp(doomedApp, identifier: "test.appzap.doomed")
        try setMode(0o555, doomedApp)
        let doomedReview = try scanner.scan(doomedApp)
        let doomed = AppTrash.move(doomedReview.items, app: doomedReview.app, trashFolder: finderTrash,
                                   history: history, trash: mover, admin: refusingAdmin)
        let deleted = try require(doomed.handoff)
        try setMode(0o755, doomedApp)
        try files.removeItem(at: doomedApp)
        try expect(label(deleted.status) == "moved deleted", "Treats a deleted app as removed")
        _ = AppTrash.cancel(deleted, history: history)

        // Finder moves the app into a Trash that already holds an item with that name, so it renames it.
        let waiting = try startHandoff("resume")
        let collision = finderTrash.appending(path: "Locked 3.42.17 PM.app", directoryHint: .isDirectory)
        try finderMove(to: collision)
        try expect(label(waiting.status) == "moved " + AppTrash.realPath(collision), "Follows the application into the Trash")
        guard case .moved(let destination) = waiting.status else { throw CheckFailure(message: "Lost the moved app") }
        let resumed = AppTrash.resume(waiting, destination: destination, history: history, trash: mover, admin: refusingAdmin)
        try expect(resumed.moved.count == 3 && resumed.failures.isEmpty && resumed.historyError == nil,
                   "Moves the related files after Finder moves the application")
        let finished = try entry(waiting)
        let movedPreference = finished.items.first { $0.originalPath == preference.path }?.trashPath
        try expect(!files.fileExists(atPath: preference.path) && movedPreference.map(files.fileExists) == true,
                   "Moves related preferences to the Trash")
        try expect(finished.items.first?.outcome == .movedInFinder, "Records the Finder move")
        try expect(finished.items.first?.trashPath == AppTrash.realPath(collision), "Finds the application under its new Trash name")
        try expect(finished.items.first?.errorMessage == nil, "Clears the denied-move message after Finder moves the app")
        try expect(finished.items.dropFirst().allSatisfy { $0.outcome == .moved }, "Records the related files as moved")

        // The user moved the app to the Trash before clicking Zap.
        try files.moveItem(at: collision, to: lockedApp)
        try write(Data([6]), to: preference)
        let secondReview = try scanner.scan(lockedApp)
        let secondSelection = secondReview.items.filter(\.selectedByDefault)
        let earlyTrash = finderTrash.appending(path: "Locked.app", directoryHint: .isDirectory)
        try files.moveItem(at: lockedApp, to: earlyTrash)
        let early = AppTrash.move(secondSelection, app: secondReview.app, trashFolder: finderTrash,
                                  history: history, trash: mover, admin: refusingAdmin)
        try expect(early.handoff == nil && early.failures.isEmpty && early.moved.count == secondSelection.count,
                   "Moves related files when the app is already in the Trash")
        try expect(!files.fileExists(atPath: preference.path), "Moves preferences of an app already in the Trash")
        let earlyEntry = try require(history.load().entries.first { $0.items.first?.outcome == .alreadyInTrash })
        try expect(earlyEntry.items.first?.trashPath == earlyTrash.path, "Records where the app is in the Trash")

        // The app is gone and not in the Trash.
        try files.moveItem(at: earlyTrash, to: lockedApp)
        try write(Data([7]), to: preference)
        let thirdReview = try scanner.scan(lockedApp)
        try files.moveItem(at: lockedApp, to: movedAway)
        let missing = AppTrash.move(thirdReview.items.filter(\.selectedByDefault), app: thirdReview.app,
                                    trashFolder: finderTrash, history: history, trash: mover, admin: refusingAdmin)
        try expect(missing.moved.isEmpty && missing.failures.first?.reason == UninstallError.missingApplication.localizedDescription,
                   "Explains that a missing app is not in the Trash")
        try expect(files.fileExists(atPath: preference.path), "Leaves related files of a missing app in place")

        // AppZap stopped while it waited for Finder.
        try files.moveItem(at: movedAway, to: lockedApp)
        try setMode(0o555, lockedApp)
        let fourthReview = try scanner.scan(lockedApp)
        let stopped = AppTrash.move(fourthReview.items.filter(\.selectedByDefault), app: fourthReview.app,
                                    trashFolder: finderTrash, history: history, trash: mover, admin: refusingAdmin)
        let stoppedHandoff = try require(stopped.handoff)
        try expect(history.resolveInterruptedHandoffs(), "Resolves zaps interrupted while waiting for Finder")
        let stoppedEntry = try entry(stoppedHandoff)
        try expect(stoppedEntry.items.first?.outcome == .interrupted, "Records the interrupted handoff")
        try expect(stoppedEntry.items.dropFirst().allSatisfy { $0.outcome == .skipped },
                   "Records related files as skipped after an interruption")
        try expect(!history.resolveInterruptedHandoffs(), "Leaves resolved history alone")
    }

    private static func checkSystemItems(root: URL, home: URL, library: URL) throws {
        let files = FileManager.default
        let identifier = "test.zapsystem.studio"
        let system = root.appending(path: "SystemLibrary", directoryHint: .isDirectory)
        let receiptsFolder = root.appending(path: "Receipts", directoryHint: .isDirectory)
        let appsFolder = root.appending(path: "SystemApps", directoryHint: .isDirectory)
        let app = appsFolder.appending(path: "Studio.app", directoryHint: .isDirectory)
        try writeApp(app, identifier: identifier, extra: [
            "SMPrivilegedExecutables": ["com.othervendor.declared": "identifier \"com.othervendor.declared\""]
        ])

        func job(_ folder: String, _ file: String, _ plist: [String: Any]) throws -> URL {
            let url = system.appending(path: folder + "/" + file)
            try write(try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0), to: url)
            return url
        }
        func tool(_ name: String) throws -> URL {
            let url = system.appending(path: "PrivilegedHelperTools/" + name)
            try write(Data([7]), to: url)
            return url
        }
        let toolsPath = system.appending(path: "PrivilegedHelperTools").path
        let namedDaemon = try job("LaunchDaemons", identifier + ".helper.plist", [
            "Label": identifier + ".helper", "Program": toolsPath + "/" + identifier + ".helper"
        ])
        let namedTool = try tool(identifier + ".helper")
        let declaredDaemon = try job("LaunchDaemons", "com.othervendor.declared.plist", ["Label": "com.othervendor.declared"])
        let declaredTool = try tool("com.othervendor.declared")
        let associatedDaemon = try job("LaunchDaemons", "net.unrelated.daemon.plist", [
            "Label": "net.unrelated.daemon", "AssociatedBundleIdentifiers": [identifier],
            "ProgramArguments": [toolsPath + "/net.unrelated.daemon-tool"]
        ])
        let programTool = try tool("net.unrelated.daemon-tool")
        let insideAgent = try job("LaunchAgents", "org.updater.check.plist", [
            "Label": "org.updater.check",
            "ProgramArguments": [app.appending(path: "Contents/MacOS/Fixture").path, "--check"]
        ])
        let supportProgram = system.appending(path: "Application Support/Vendor Shared/agent.app/Contents/MacOS/agent")
        try write(Data([1]), to: supportProgram)
        let supportAgent = try job("LaunchAgents", identifier + ".agent.plist", [
            "Label": "vendor.agent", "Program": supportProgram.path
        ])
        let developerAgent = try job("LaunchAgents", "test.zapsystem.updater.plist", ["Label": "test.zapsystem.updater"])
        let developerTool = try tool("test.zapsystem.other")
        let unrelatedAgent = try job("LaunchAgents", "com.example.unrelated.plist", ["Label": "com.example.unrelated"])
        let unreadableDaemon = try job("LaunchDaemons", identifier + ".private.plist", ["Label": "ignored"])
        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableDaemon.path)
        defer { try? files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadableDaemon.path) }
        let userAgent = library.appending(path: "LaunchAgents/" + identifier + ".login.plist")
        try write(try PropertyListSerialization.data(fromPropertyList: ["Label": identifier + ".login"],
                                                      format: .xml, options: 0), to: userAgent)
        let systemSupport = system.appending(path: "Application Support/" + identifier + "/data.bin")
        let systemPreference = system.appending(path: "Preferences/" + identifier + ".plist")
        let systemCacheByName = system.appending(path: "Caches/Fixture/cache.bin")
        for file in [systemSupport, systemPreference, systemCacheByName] { try write(Data([1, 2]), to: file) }

        let prefix = String(appsFolder.path.dropFirst())
        func receipt(_ id: String, prefix: String) throws -> URL {
            let url = receiptsFolder.appending(path: id + ".plist")
            try write(try PropertyListSerialization.data(fromPropertyList: [
                "PackageIdentifier": id, "InstallPrefixPath": prefix
            ], format: .xml, options: 0), to: url)
            return url
        }
        let ownReceipt = try receipt("test.zapsystem.pkg", prefix: prefix)
        let suiteReceipt = try receipt("test.zapsystem.suite", prefix: prefix)
        let otherReceipt = try receipt("test.zapsystem.other", prefix: prefix)
        let appleReceipt = try receipt("com.apple.pkg.Studio", prefix: prefix)
        let fileLists: [String: [String]] = [
            "test.zapsystem.pkg": ["._Studio.app", "Studio.app", "Studio.app/Contents", "Studio.app/Contents/Info.plist"],
            "test.zapsystem.suite": ["Studio.app", "Other.app", "Other.app/Contents"],
            "test.zapsystem.other": ["Other.app"],
            "com.apple.pkg.Studio": ["Studio.app"],
        ]
        let receipts = PackageReceipts(directory: receiptsFolder) { fileLists[$0] }
        let scanner = UninstallScanner(home: home, ownBundle: root.appending(path: "AppZap.app"),
                                       systemLibrary: system, receipts: receipts)
        let review = try scanner.scan(app)
        let found = Dictionary(uniqueKeysWithValues: review.items.map { ($0.url.path, $0) })
        func selected(_ url: URL) -> Bool? { found[url.path]?.selectedByDefault }

        try expect(selected(namedDaemon) == true && found[namedDaemon.path]?.kind == .launchDaemon,
                   "Selects launch daemons named with the bundle identifier")
        try expect(selected(namedTool) == true && found[namedTool.path]?.kind == .helperTool,
                   "Selects helper tools named with the bundle identifier")
        try expect(selected(declaredDaemon) == true && selected(declaredTool) == true,
                   "Selects helpers the app declares in SMPrivilegedExecutables")
        try expect(selected(associatedDaemon) == true, "Selects jobs associated with the bundle identifier")
        try expect(selected(programTool) == true, "Selects the helper tool a matched job runs")
        try expect(selected(insideAgent) == true && found[insideAgent.path]?.kind == .launchAgent,
                   "Selects jobs that run a program inside the app")
        try expect(selected(supportAgent) == true, "Selects agents named with the bundle identifier")
        try expect(found[supportProgram.path.components(separatedBy: "/agent.app")[0]]?.match == .backgroundProgram,
                   "Lists the support folder that holds a matched job's program")
        try expect(selected(URL(filePath: supportProgram.path.components(separatedBy: "/agent.app")[0])) == false,
                   "Leaves a matched job's support folder unchecked")
        try expect(found[developerAgent.path]?.match == .developer && selected(developerAgent) == false,
                   "Lists same-developer jobs unchecked")
        try expect(found[developerTool.path]?.match == .developer && selected(developerTool) == false,
                   "Lists same-developer helper tools unchecked")
        try expect(found[unrelatedAgent.path] == nil, "Leaves unrelated jobs alone")
        try expect(selected(unreadableDaemon) == true, "Matches property lists only root can read by name")
        try expect(selected(userAgent) == true, "Selects the user's own launch agents for the app")
        try expect(selected(systemSupport.deletingLastPathComponent()) == true,
                   "Selects shared Application Support named with the bundle identifier")
        try expect(selected(systemPreference) == true, "Selects shared preferences")
        try expect(found[systemCacheByName.deletingLastPathComponent().path]?.match == .name,
                   "Lists shared caches matched by name unchecked")
        try expect(selected(ownReceipt) == true && found[ownReceipt.path]?.kind == .receipt,
                   "Selects the receipt of the package that installed the app")
        try expect(found[suiteReceipt.path]?.match == .sharedPackage && selected(suiteReceipt) == false,
                   "Leaves receipts of packages that installed other apps unchecked")
        try expect(found[otherReceipt.path] == nil, "Leaves receipts of other packages alone")
        try expect(found[appleReceipt.path] == nil, "Leaves Apple receipts alone")
    }

    // Runs the real root script through /bin/sh as the current user, with stand-ins for launchctl and
    // pkgutil, on items the check treats as needing an administrator.
    private static func checkAdminMoves(root: URL) throws {
        let files = FileManager.default
        let base = root.appending(path: "AdminMoves", directoryHint: .isDirectory)
        let home = base.appending(path: "Home", directoryHint: .isDirectory)
        let trash = home.appending(path: ".Trash", directoryHint: .isDirectory)
        let system = base.appending(path: "Library", directoryHint: .isDirectory)
        let receiptsFolder = base.appending(path: "receipts", directoryHint: .isDirectory)
        let appsFolder = base.appending(path: "Applications", directoryHint: .isDirectory)
        let identifier = "test.zapadmin.studio"
        let app = appsFolder.appending(path: "Admin's Studio.app", directoryHint: .isDirectory)
        try writeApp(app, identifier: identifier)
        try files.createDirectory(at: trash, withIntermediateDirectories: true)

        func plist(_ url: URL, _ contents: [String: Any]) throws -> URL {
            try write(try PropertyListSerialization.data(fromPropertyList: contents, format: .xml, options: 0), to: url)
            return url
        }
        let daemon = try plist(system.appending(path: "LaunchDaemons/\(identifier).plist"), ["Label": identifier])
        let agent = try plist(system.appending(path: "LaunchAgents/\(identifier).plist"), ["Label": identifier + ".agent"])
        let helper = system.appending(path: "PrivilegedHelperTools/\(identifier).helper")
        let support = system.appending(path: "Application Support/\(identifier)/it's data.bin")
        let preference = home.appending(path: "Library/Preferences/\(identifier).plist")
        let userAgent = try plist(home.appending(path: "Library/LaunchAgents/\(identifier).login.plist"),
                                  ["Label": identifier + ".login"])
        for file in [helper, support, preference] { try write(Data([4, 2]), to: file) }
        let receiptID = "test.zapadmin.pkg"
        let receipt = try plist(receiptsFolder.appending(path: receiptID + ".plist"), [
            "PackageIdentifier": receiptID, "InstallPrefixPath": String(appsFolder.path.dropFirst())
        ])
        let bom = receiptsFolder.appending(path: receiptID + ".bom")
        try write(Data([9]), to: bom)

        // Stand-ins for launchctl and pkgutil. launchctl logs whether the property list was still in
        // place, then runs a one-time script, if the check left one, while the job "stops".
        let launchctlLog = base.appending(path: "launchctl.log")
        let launchctlHook = base.appending(path: "launchctl-hook.sh")
        let launchctl = base.appending(path: "launchctl")
        try write(Data("""
        #!/bin/sh
        if [ -e "$3" ]; then state=present; else state=gone; fi
        echo "$1 $2 $3 $state" >> \(AdminMove.shellQuoted(launchctlLog.path))
        if [ -f \(AdminMove.shellQuoted(launchctlHook.path)) ]; then
          /bin/sh \(AdminMove.shellQuoted(launchctlHook.path)); /bin/rm -f \(AdminMove.shellQuoted(launchctlHook.path))
        fi

        """.utf8), to: launchctl)
        let forgetFails = base.appending(path: "forget-fails")
        let pkgutil = base.appending(path: "pkgutil")
        try write(Data("""
        #!/bin/sh
        [ "$1" = --forget ] || exit 1
        [ -e \(AdminMove.shellQuoted(forgetFails.path)) ] && exit 1
        /bin/rm -f -- \(AdminMove.shellQuoted(receiptsFolder.path))/"$2.plist" \(AdminMove.shellQuoted(receiptsFolder.path))/"$2.bom"

        """.utf8), to: pkgutil)
        for tool in [launchctl, pkgutil] { try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path) }

        final class Log: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String] = []
            func add(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
            var all: [String] { lock.lock(); defer { lock.unlock() }; return values }
        }
        let prompts = Log()
        let printed = Log()
        let stoppedJobs = Log()
        // Runs the script as the current user. Like launchd, it hands AppZap nothing the script
        // printed, so AppZap works out each result from disk; the check keeps the lines for itself.
        let shell: AdminMove.Runner = { request in
            prompts.add(request.prompt)
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sh")
            process.arguments = ["-c", request.command]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return .failed("Could not run /bin/sh.") }
            printed.add(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            process.waitUntilExit()
            return .finished
        }
        func admin(_ run: @escaping AdminMove.Runner,
                   needs: (@Sendable (ReviewItem) -> Bool)? = nil) -> AdminMove {
            AdminMove(run: run, launchctl: launchctl.path, pkgutil: pkgutil.path, receipts: receiptsFolder.path,
                      needsAdministrator: needs ?? { item in
                          item.kind == .receipt || item.kind == .application || item.url.path.hasPrefix(system.path + "/")
                      },
                      stopUserJob: { stoppedJobs.add($0.path) })
        }
        // How the script reaches an item: through its folder's device and inode.
        func volumePath(_ url: URL) throws -> String {
            let folder = try require(FileStamp(url.deletingLastPathComponent()))
            return "/.vol/\(folder.device)/\(folder.inode)/\(url.lastPathComponent)"
        }
        func trashContents() -> Set<String> { Set((try? files.contentsOfDirectory(atPath: trash.path)) ?? []) }
        func run(_ tool: String, _ arguments: [String]) -> String {
            let process = Process()
            process.executableURL = URL(filePath: tool)
            process.arguments = arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return "" }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
        // Access control list entries, one line each after the item's own line.
        func hasACL(_ url: URL) -> Bool {
            run("/bin/ls", ["-led", url.path]).split(separator: "\n").count > 1
        }
        // Like the Trash, adds a number to a name that is already there.
        let mover: AppTrash.Mover = { url in
            var destination = trash.appending(path: url.lastPathComponent)
            var number = 2
            while FileManager.default.fileExists(atPath: destination.path) {
                destination = trash.appending(path: url.deletingPathExtension().lastPathComponent + " \(number)"
                                              + (url.pathExtension.isEmpty ? "" : "." + url.pathExtension))
                number += 1
            }
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
        let history = ZapHistory(directory: base.appending(path: "History", directoryHint: .isDirectory))
        let receipts = PackageReceipts(directory: receiptsFolder) { $0 == receiptID ? ["Admin's Studio.app"] : nil }
        let scanner = UninstallScanner(home: home, ownBundle: root.appending(path: "AppZap.app"),
                                       systemLibrary: system, receipts: receipts)
        func review() throws -> (UninstallReview, [ReviewItem]) {
            let review = try scanner.scan(app)
            return (review, review.items.filter(\.selectedByDefault))
        }
        let sources = [app, daemon, agent, helper, support.deletingLastPathComponent(), preference, userAgent, receipt]

        // The user cancels the password: nothing moves, and the related files are skipped.
        let (canceledReview, canceledSelection) = try review()
        try expect(Set(canceledSelection.map(\.url.path)) == Set(sources.map(\.path)),
                   "Selects the app's system files and receipt for an administrator move")
        let canceled = AppTrash.move(canceledSelection, app: canceledReview.app, trashFolder: trash, history: history,
                                     trash: mover, admin: admin { _ in .canceled })
        try expect(canceled.moved.isEmpty && canceled.handoff == nil
                   && canceled.failures.first?.reason == UninstallError.canceledPassword.localizedDescription
                   && canceled.skipped.count == canceledSelection.count - 1,
                   "Leaves everything in place when the password is canceled")
        try expect(sources.allSatisfy { files.fileExists(atPath: $0.path) }, "Moves nothing without the password")

        // The administrator move cannot run: Finder gets the app, and nothing else moves yet.
        let refused = AppTrash.move(canceledSelection, app: canceledReview.app, trashFolder: trash, history: history,
                                    trash: mover, admin: admin { _ in .failed("The administrator step is blocked.") })
        try expect(refused.handoff?.application.url.path == app.path && refused.handoff?.reason == "The administrator step is blocked.",
                   "Hands the app to Finder when the administrator move cannot run")
        if let handoff = refused.handoff { _ = AppTrash.cancel(handoff, history: history) }

        // Someone swaps the Trash folder after AppZap measured it: the script refuses to work there.
        let realTrash = home.appending(path: ".Trash-real", directoryHint: .isDirectory)
        let swapped = AppTrash.move(canceledSelection, app: canceledReview.app, trashFolder: trash, history: history,
                                    trash: mover, admin: admin { request in
                                        try? FileManager.default.moveItem(at: trash, to: realTrash)
                                        try? FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
                                        return shell(request)
                                    })
        let swappedTrashWasEmpty = trashContents().isEmpty
        try files.removeItem(at: trash)
        try files.moveItem(at: realTrash, to: trash)
        try expect(swapped.moved.isEmpty && swapped.handoff?.reason == UninstallError.missingTrash.localizedDescription,
                   "Refuses to move items into a Trash that changed")
        try expect(swappedTrashWasEmpty && sources.allSatisfy { files.fileExists(atPath: $0.path) },
                   "Moves nothing into a changed Trash")
        if let handoff = swapped.handoff { _ = AppTrash.cancel(handoff, history: history) }

        // One password moves the app, its system files and its receipt.
        let (fullReview, fullSelection) = try review()
        let daemonPath = try volumePath(daemon), agentPath = try volumePath(agent)
        let promptsBefore = prompts.all.count
        // An access control list on the Trash that new folders inherit must not survive setup.
        _ = run("/bin/chmod", ["+a", "everyone allow add_file,add_subdirectory,delete_child,file_inherit,directory_inherit",
                               trash.path])
        try expect(hasACL(trash), "Gives the stand-in Trash an inheritable access control list")
        let full = AppTrash.move(fullSelection, app: fullReview.app, trashFolder: trash, history: history,
                                 trash: mover, admin: admin(shell))
        try expect(full.failures.isEmpty && full.handoff == nil && full.historyError == nil
                   && full.moved.count == fullSelection.count, "Moves everything after one administrator password")
        try expect(prompts.all.count == promptsBefore + 1, "Asks for the password once per zap")
        let folder = trash.appending(path: fullReview.app.name + " (AppZap)", directoryHint: .isDirectory)
        try expect(prompts.all.last == "AppZap wants to move \(fullReview.app.name) and 4 of its files to the Trash and remove 1 installer receipt.",
                   "Explains the administrator move in the password dialog")
        try expect(sources.allSatisfy { !files.fileExists(atPath: $0.path) }, "Moves every selected item")
        try expect(files.fileExists(atPath: folder.appending(path: "Admin's Studio.app/Contents/Info.plist").path),
                   "Puts the app in a new folder in the Trash")
        let names = Set((try? files.contentsOfDirectory(atPath: folder.path)) ?? [])
        try expect(names.isSuperset(of: [identifier + ".plist", identifier + " 2.plist", identifier + ".helper",
                                         identifier, receiptID + ".plist", receiptID + ".bom"]),
                   "Gives items with the same name different names in the folder")
        let folderMode = ((try? files.attributesOfItem(atPath: folder.path))?[.posixPermissions] as? Int) ?? 0
        try expect(folderMode == 0o755 && !hasACL(folder), "Makes the new Trash folder writable only by its owner")
        _ = run("/bin/chmod", ["-N", trash.path])
        try expect(files.fileExists(atPath: trash.appending(path: identifier + ".plist").path),
                   "Moves the user's own files without the administrator")
        let jobs = (try? String(contentsOf: launchctlLog, encoding: .utf8)) ?? ""
        try expect(jobs.contains("bootout system \(daemonPath) present") && jobs.contains("bootout gui/\(getuid()) \(agentPath) present"),
                   "Stops launch daemons and agents, reached through their folders, before moving them")
        try expect(stoppedJobs.all == [userAgent.path], "Stops the user's launch agent before moving it")
        let fullEntry = try require(history.load().entries.first { $0.items.contains { $0.outcome == .forgotten } })
        let receiptEntry = try require(fullEntry.items.first { $0.kind == .receipt })
        try expect(receiptEntry.trashPath == folder.appending(path: receiptID + ".plist").path,
                   "Records the receipt copy kept in the Trash")
        try expect(fullEntry.items.allSatisfy { $0.outcome == .moved || $0.outcome == .forgotten },
                   "Records the administrator moves")
        try expect(fullEntry.items.first?.trashPath == folder.appending(path: "Admin's Studio.app").path,
                   "Records where the app is in the Trash")

        // Another zap of the same app uses a new folder. An item replaced while the password dialog
        // is up stays, and the script itself refuses it.
        try writeApp(app, identifier: identifier)
        try write(Data([3]), to: helper)
        let (secondReview, secondSelection) = try review()
        let second = AppTrash.move(secondSelection, app: secondReview.app, trashFolder: trash, history: history,
                                   trash: mover, admin: admin { request in
                                       try? FileManager.default.removeItem(at: helper)
                                       try? Data([5]).write(to: helper)
                                       return shell(request)
                                   })
        try expect(files.fileExists(atPath: trash.appending(path: secondReview.app.name + " (AppZap 2)/Admin's Studio.app").path),
                   "Uses a new Trash folder for each administrator move")
        try expect(second.failures.count == 1 && second.failures.first?.item.url.path == helper.path
                   && second.failures.first?.reason == UninstallError.changedItem.localizedDescription
                   && files.fileExists(atPath: helper.path), "Leaves an item that changed after the scan")
        try expect(second.moved.count == secondSelection.count - 1, "Confirms the other moves on disk")
        try expect(printed.all.last?.contains("fail 1 changed") == true, "The script itself refuses the changed item")

        // While the script stops a launch agent, malware swaps the agent's folder for a link to
        // another folder holding a file with the same name. Root still moves the agent it scanned.
        // A receipt that macOS will not forget stays, and the script removes its copy.
        try writeApp(app, identifier: identifier)
        let swappedAgent = try plist(agent, ["Label": identifier + ".agent"])
        let victimFolder = base.appending(path: "Protected", directoryHint: .isDirectory)
        let victim = try plist(victimFolder.appending(path: agent.lastPathComponent), ["Label": "protected"])
        let agentsFolder = agent.deletingLastPathComponent(), oldAgents = system.appending(path: "LaunchAgents-old")
        try write(Data("""
        /bin/mv \(AdminMove.shellQuoted(agentsFolder.path)) \(AdminMove.shellQuoted(oldAgents.path))
        /bin/ln -s \(AdminMove.shellQuoted(victimFolder.path)) \(AdminMove.shellQuoted(agentsFolder.path))

        """.utf8), to: launchctlHook)
        _ = try plist(receipt, ["PackageIdentifier": receiptID, "InstallPrefixPath": String(appsFolder.path.dropFirst())])
        try write(Data(), to: forgetFails)
        let (raceReview, raceSelection) = try review()
        let agentStamp = try require(FileStamp(swappedAgent)), victimStamp = try require(FileStamp(victim))
        let race = AppTrash.move(raceSelection, app: raceReview.app, trashFolder: trash, history: history,
                                 trash: mover, admin: admin(shell))
        let raceFolder = trash.appending(path: raceReview.app.name + " (AppZap 3)", directoryHint: .isDirectory)
        try expect(FileStamp(victim).map { $0.isSameItem(as: victimStamp) } == true
                   && FileStamp(raceFolder.appending(path: agent.lastPathComponent)).map { $0.isSameItem(as: agentStamp) } == true,
                   "Moves the scanned agent, not a file a swapped folder points to")
        try expect(race.moved.contains { $0.url.path == agent.path }, "Confirms the agent's move by its identity")
        try expect(race.failures.map(\.item.url.path) == [receipt.path]
                   && race.failures.first?.reason == "macOS could not forget this installer receipt."
                   && files.fileExists(atPath: receipt.path)
                   && !files.fileExists(atPath: raceFolder.appending(path: receiptID + ".plist").path),
                   "Keeps a receipt macOS will not forget, without a copy in the Trash")
        try files.removeItem(at: agentsFolder)
        try files.moveItem(at: oldAgents, to: agentsFolder)
        try files.removeItem(at: forgetFails)

        // The script cannot move the app: Finder gets it, the app's other files wait, and no empty
        // folder is left in the Trash.
        try writeApp(app, identifier: identifier)
        let (stuckReview, stuckSelection) = try review()
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: appsFolder.path)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: appsFolder.path) }
        let trashBefore = trashContents()
        let stuck = AppTrash.move(stuckSelection, app: stuckReview.app, trashFolder: trash, history: history,
                                  trash: mover, admin: admin(shell))
        try expect(stuck.handoff?.application.url.path == app.path && stuck.moved.isEmpty
                   && stuck.handoff?.reason == "The administrator step did not move this item.",
                   "Hands the app to Finder when the script could not move it")
        try expect(files.fileExists(atPath: receipt.path), "Leaves the app's files until the app moves")
        try expect(trashContents() == trashBefore, "Removes the new Trash folder when nothing went into it")
        if let handoff = stuck.handoff { _ = AppTrash.cancel(handoff, history: history) }
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: appsFolder.path)

        // The user may move the app, but macOS refuses (as App Management can): Finder gets the app
        // straight away, without a password dialog.
        let (deniedReview, deniedSelection) = try review()
        let promptsBeforeDenied = prompts.all.count
        let denied = AppTrash.move(deniedSelection, app: deniedReview.app, trashFolder: trash, history: history,
                                   trash: { url in
                                       if url.pathExtension == "app" { throw CocoaError(.fileWriteNoPermission) }
                                       return try mover(url)
                                   },
                                   admin: admin(shell, needs: { $0.kind == .receipt }))
        try expect(denied.handoff?.application.url.path == app.path && prompts.all.count == promptsBeforeDenied,
                   "Hands an app macOS refused to Finder without asking for a password")
        if let handoff = denied.handoff { _ = AppTrash.cancel(handoff, history: history) }

        // The script moves everything, but something puts the app back before AppZap checks the disk.
        // The other files that moved are recorded, and the handoff waits only for what is left.
        // Meanwhile a launch agent is swapped for a sibling after the script checked it: root moves
        // the sibling to its staging name, sees it is not the scanned file, and puts it back. A daemon
        // list that others can write is moved without stopping a job.
        let unstopped = try plist(daemon, ["Label": identifier])
        try files.setAttributes([.posixPermissions: 0o664], ofItemAtPath: unstopped.path)
        let scannedAgent = try plist(agent, ["Label": identifier + ".agent"])
        let sibling = try plist(agent.deletingLastPathComponent().appending(path: "sibling.plist"), ["Label": "sibling"])
        let parked = agent.deletingLastPathComponent().appending(path: "parked.plist")
        try write(Data("""
        /bin/mv \(AdminMove.shellQuoted(agent.path)) \(AdminMove.shellQuoted(parked.path))
        /bin/mv \(AdminMove.shellQuoted(sibling.path)) \(AdminMove.shellQuoted(agent.path))

        """.utf8), to: launchctlHook)
        try write(Data([4, 2]), to: helper)
        try write(Data([7]), to: preference)
        try write(Data([9]), to: bom)
        let scannedAgentStamp = try require(FileStamp(scannedAgent)), siblingStamp = try require(FileStamp(sibling))
        let putBack: AdminMove.Runner = { request in
            let outcome = shell(request)
            if let folder = request.folder {
                try? FileManager.default.moveItem(at: folder.appending(path: app.lastPathComponent), to: app)
            }
            return outcome
        }
        let (partialReview, partialSelection) = try review()
        let partialLog = (try? String(contentsOf: launchctlLog, encoding: .utf8)) ?? ""
        let partial = AppTrash.move(partialSelection, app: partialReview.app, trashFolder: trash, history: history,
                                    trash: mover, admin: admin(putBack))
        let partialFolder = trash.appending(path: partialReview.app.name + " (AppZap 4)", directoryHint: .isDirectory)
        let partialHandoff = try require(partial.handoff)
        let doneKinds = Set(partial.moved.map(\.kind))
        try expect(doneKinds == [.launchDaemon, .helperTool, .receipt]
                   && partialHandoff.alreadyMoved.count == 3
                   && partialHandoff.remaining.map(\.url.path).sorted() == [agent.path, preference.path].sorted(),
                   "Records the files an administrator step moved before a handoff")
        try expect(FileStamp(agent).map { $0.isSameItem(as: siblingStamp) } == true
                   && FileStamp(parked).map { $0.isSameItem(as: scannedAgentStamp) } == true
                   && !((try? files.contentsOfDirectory(atPath: partialFolder.path)) ?? []).contains {
                       $0 == agent.lastPathComponent || $0.hasPrefix(".appzap-")
                   },
                   "Puts back an item that was swapped after the check, and moves nothing in its place")
        let newLog = String(((try? String(contentsOf: launchctlLog, encoding: .utf8)) ?? "").dropFirst(partialLog.count))
        try expect(!newLog.contains("bootout system"), "Does not stop a job whose list others can write")
        try expect(partial.moved.contains { $0.url.path == unstopped.path }, "Still moves that daemon list")
        _ = AppTrash.cancel(partialHandoff, history: history)
        let canceledEntry = try require(history.load().entries.first { $0.id == partialHandoff.entry.id })
        try expect(canceledEntry.items.filter(\.outcome.isDone).count == 3
                   && canceledEntry.items.filter { $0.outcome == .skipped }.count == 2,
                   "Keeps the recorded moves when the handoff is canceled")
        try files.removeItem(at: agent)
        try files.moveItem(at: parked, to: agent)

        // The same, but Finder then moves the app: the zap goes on without another password, and
        // counts every item once.
        _ = try plist(daemon, ["Label": identifier])
        try write(Data([4, 2]), to: helper)
        _ = try plist(receipt, ["PackageIdentifier": receiptID, "InstallPrefixPath": String(appsFolder.path.dropFirst())])
        let (resumeReview, resumeSelection) = try review()
        let resumed = try require(AppTrash.move(resumeSelection, app: resumeReview.app, trashFolder: trash,
                                                history: history, trash: mover, admin: admin(putBack)).handoff)
        let promptsBeforeResume = prompts.all.count
        let finderCopy = try mover(app)
        let resume = AppTrash.resume(resumed, destination: finderCopy, history: history, trash: mover, admin: admin(shell))
        try expect(prompts.all.count == promptsBeforeResume && resume.failures.isEmpty
                   && resume.moved.count == resumeSelection.count
                   && Set(resume.moved.map(\.id)).count == resume.moved.count,
                   "Resumes after Finder without another password and counts each item once")
    }

    private static func writeApp(_ url: URL, identifier: String, extra: [String: Any] = [:]) throws {
        let contents = url.appending(path: "Contents", directoryHint: .isDirectory)
        var info: [String: Any] = [
            "CFBundleName": "Fixture",
            "CFBundleIdentifier": identifier,
            "CFBundlePackageType": "APPL",
            "CFBundleExecutable": "Fixture"
        ]
        info.merge(extra) { _, new in new }
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try write(plist, to: contents.appending(path: "Info.plist"))
        let binaries = contents.appending(path: "MacOS", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: binaries.appending(path: "Fixture"))
    }

    private static func signApp(_ app: URL, group: String, in root: URL) throws {
        let entitlementFile = root.appending(path: "Entitlements.plist")
        let entitlements = try PropertyListSerialization.data(
            fromPropertyList: ["com.apple.security.application-groups": [group]], format: .xml, options: 0
        )
        try write(entitlements, to: entitlementFile)
        let signing = Process()
        signing.executableURL = URL(filePath: "/usr/bin/codesign")
        signing.arguments = ["--force", "--sign", "-", "--entitlements", entitlementFile.path, app.path]
        try signing.run()
        signing.waitUntilExit()
        try expect(signing.terminationStatus == 0, "Signs the shared group fixture")
    }

    private static func write(_ data: Data, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw CheckFailure(message: message) }
    }

    private static func require<Value>(_ value: Value?) throws -> Value {
        guard let value else { throw CheckFailure(message: "Missing fixture from scan") }
        return value
    }

    private struct CheckFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
