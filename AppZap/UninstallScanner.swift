import Darwin.membership
import Foundation
import Security

struct InstalledApp: Identifiable, Sendable {
    let url: URL
    let name: String
    let bundleIdentifier: String?
    let version: String?
    let stamp: FileStamp
    // The current user cannot write the bundle folder, so moving it out of its folder needs an
    // administrator. Apps installed by the App Store or by an installer package are owned by root.
    let requiresAdministrator: Bool

    var id: URL { url }
}

struct FileStamp: Equatable, Codable, Sendable {
    let device: dev_t
    let inode: ino_t
    let kind: mode_t
    let flags: UInt32

    enum Lookup: Sendable {
        case found(FileStamp)
        // Nothing exists at the path (ENOENT or ENOTDIR).
        case missing
        // lstat failed for another reason, such as a sandbox denial.
        case unknown
    }

    init?(_ url: URL) {
        guard case .found(let stamp) = Self.lookup(url) else { return nil }
        self = stamp
    }

    init(_ metadata: stat) {
        device = metadata.st_dev
        inode = metadata.st_ino
        kind = metadata.st_mode & mode_t(S_IFMT)
        flags = metadata.st_flags
    }

    // Reads the item at a path without following links, in a single lstat call.
    static func lookup(_ url: URL) -> Lookup {
        var metadata = stat()
        let failure: Int32? = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return EINVAL }
            return lstat(path, &metadata) == 0 ? nil : errno
        }
        guard let failure else { return .found(FileStamp(metadata)) }
        return failure == ENOENT || failure == ENOTDIR ? .missing : .unknown
    }

    // Same file system object, even if its flags changed.
    func isSameItem(as other: FileStamp) -> Bool {
        device == other.device && inode == other.inode && kind == other.kind
    }

    var isDirectory: Bool { kind == S_IFDIR }
    var isRegularFile: Bool { kind == S_IFREG }
    var canReview: Bool { (isDirectory || isRegularFile) && flags & UInt32(SF_RESTRICTED) == 0 }
}

struct ReviewItem: Identifiable, Sendable {
    enum Match: String, Codable, Sendable {
        case bundle
        case name
        case sharedGroup
        // Background items and helper tools named with the same developer prefix as the app.
        case developer
        // A folder that holds the program of a background item matched to the app.
        case backgroundProgram
        // An installer receipt whose package also installed other apps.
        case sharedPackage

        var reviewHint: String? {
            switch self {
            case .bundle: nil
            case .name: "Name match"
            case .sharedGroup: "Shared app group"
            case .developer: "Same developer"
            case .backgroundProgram: "Used by a background item"
            case .sharedPackage: "Package installed other apps too"
            }
        }
    }

    enum Kind: String, Codable, Sendable {
        case application = "Application"
        case support = "Support"
        case preferences = "Preferences"
        case caches = "Caches"
        case savedState = "Saved State"
        case container = "Container"
        case sharedContainer = "Shared Container"
        case scripts = "Scripts"
        case logs = "Logs"
        case webData = "Web Data"
        case launchAgent = "Launch Agent"
        case launchDaemon = "Launch Daemon"
        case helperTool = "Helper Tool"
        // AppZap copies the receipt's property list and bill of materials into the Trash folder,
        // then tells macOS to forget the package (pkgutil --forget).
        case receipt = "Installer Receipt"
    }

    let url: URL
    let kind: Kind
    let stamp: FileStamp
    let match: Match
    let bytes: Int64
    let sizeIsPartial: Bool
    // The current user cannot move it, so AppZap moves it as root after an administrator password.
    // Receipts always need one, because only root can change the receipt database.
    let requiresAdministrator: Bool

    var id: URL { url }
    var selectedByDefault: Bool { match == .bundle }

    var pathLabel: String { (url.path as NSString).abbreviatingWithTildeInPath }

    static func sizeLabel(for items: [Self]) -> String {
        let bytes = items.reduce(Int64(0)) { $0 + $1.bytes }
        let prefix = items.contains(where: \.sizeIsPartial) ? "≥ " : ""
        return prefix + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

struct UninstallReview: Sendable {
    let app: InstalledApp
    var items: [ReviewItem]
}

enum UninstallError: LocalizedError {
    case invalidApplication
    case protectedApplication
    case changedItem
    case missingApplication
    case movedOutsideTrash
    case canceledPassword
    case otherDisk
    case missingTrash
    case unconfirmedMove

    var errorDescription: String? {
        switch self {
        case .invalidApplication: "AppZap needs a macOS application bundle."
        case .protectedApplication: "This application is managed by macOS or is AppZap itself."
        case .changedItem: "This item changed after the scan. Scan the app again to review it."
        case .missingApplication: "This app is no longer in its folder, and AppZap did not find it in the Trash."
        case .movedOutsideTrash: "This app moved to another folder instead of the Trash."
        case .canceledPassword: "The administrator password was canceled."
        case .otherDisk: "This item is on a different disk than your Trash, so AppZap cannot move it as an administrator."
        case .missingTrash: "AppZap could not find your Trash folder."
        case .unconfirmedMove: "AppZap could not confirm that this item reached the Trash."
        }
    }
}

struct UninstallScanner: Sendable {
    private let home: URL
    private let ownBundle: URL
    private let library: URL
    // The Library folder shared by all users, or nil to leave system-level items out.
    private let systemLibrary: URL?
    private let receipts: PackageReceipts?
    let trash: URL
    private let protectedRoots = ["/System", "/usr", "/bin", "/sbin", "/Library/Apple",
                                  "/private/etc", "/private/var/db", "/private/var/root"]

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         ownBundle: URL = Bundle.main.bundleURL,
         systemLibrary: URL? = URL(filePath: "/Library", directoryHint: .isDirectory),
         receipts: PackageReceipts? = PackageReceipts()) {
        self.home = home.standardizedFileURL.resolvingSymlinksInPath()
        self.ownBundle = ownBundle.standardizedFileURL.resolvingSymlinksInPath()
        self.systemLibrary = systemLibrary?.standardizedFileURL.resolvingSymlinksInPath()
        self.receipts = receipts
        library = self.home.appending(path: "Library", directoryHint: .isDirectory)
        trash = self.home.appending(path: ".Trash", directoryHint: .isDirectory)
    }

    func installedApps() -> [InstalledApp] {
        installedApps(in: [URL(filePath: "/Applications", directoryHint: .isDirectory),
                           home.appending(path: "Applications", directoryHint: .isDirectory)])
    }

    func installedApps(in roots: [URL]) -> [InstalledApp] {
        var apps: [URL: InstalledApp] = [:]
        for root in roots {
            for url in childApplications(in: root, remainingDepth: 2) {
                if let app = try? application(at: url) {
                    apps[app.id] = app
                }
            }
        }
        return apps.values.sorted { first, second in
            let comparison = first.name.localizedStandardCompare(second.name)
            return comparison == .orderedSame ? first.url.path < second.url.path : comparison == .orderedAscending
        }
    }

    private func childApplications(in directory: URL, remainingDepth: Int) -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        let children = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        )) ?? []
        var apps: [URL] = []
        for child in children {
            guard let values = try? child.resourceValues(forKeys: keys),
                  values.isDirectory == true, values.isSymbolicLink != true else { continue }
            if child.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
                apps.append(child)
            } else if remainingDepth > 0, values.isPackage != true {
                apps += childApplications(in: child, remainingDepth: remainingDepth - 1)
            }
        }
        return apps
    }

    func application(at location: URL) throws -> InstalledApp {
        guard location.isFileURL,
              location.pathExtension.caseInsensitiveCompare("app") == .orderedSame else {
            throw UninstallError.invalidApplication
        }
        let url = location.standardizedFileURL
        let realURL = url.resolvingSymlinksInPath()
        guard url.path == realURL.path,
              !protectedRoots.contains(where: { isInside(url, root: $0) }),
              !isInside(url, root: trash.path),
              !url.pathComponents.contains(where: { $0.lowercased() == ".trashes" }),
              !url.deletingLastPathComponent().pathComponents.contains(where: {
                  $0.lowercased().hasSuffix(".app")
              }) else {
            throw UninstallError.protectedApplication
        }
        guard let stamp = FileStamp(url), stamp.isDirectory else {
            throw UninstallError.invalidApplication
        }
        guard stamp.canReview, url.path != ownBundle.path, stamp != FileStamp(ownBundle) else {
            throw UninstallError.protectedApplication
        }
        guard let info = Bundle(url: url)?.infoDictionary,
              info["CFBundlePackageType"] as? String == "APPL" else {
            throw UninstallError.invalidApplication
        }

        let name = [info["CFBundleDisplayName"], info["CFBundleName"]]
            .compactMap { $0 as? String }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let rawIdentifier = info["CFBundleIdentifier"] as? String
        return InstalledApp(
            url: url,
            name: name ?? url.deletingPathExtension().lastPathComponent,
            bundleIdentifier: rawIdentifier.flatMap { isBundleIdentifier($0) ? $0 : nil },
            version: info["CFBundleShortVersionString"] as? String,
            stamp: stamp,
            requiresAdministrator: Self.requiresAdministrator(at: url)
        )
    }

    // Whether the file permissions keep the current user from moving the item, so that only an
    // administrator can; AppZap then moves it as root after one password. Moving any item needs
    // write access to the folder that contains it, and in a folder with the sticky bit, ownership
    // of the item or of that folder. Moving a folder to another parent also needs write access to
    // the folder itself, because its ".." entry changes; a read-only file can still move. This reads the owner and mode bits instead of calling access(2)
    // with W_OK, because macOS can route that call through App Management, and once App Management
    // lists AppZap as not allowed, access(2) fails with EPERM for every app. Access control lists
    // are ignored, and the locked flag is not a permission an administrator password changes.
    static func requiresAdministrator(at url: URL) -> Bool {
        let user = geteuid()
        guard user != 0, let bundle = metadata(of: url) else { return false }
        if bundle.st_mode & S_IFMT == S_IFDIR, !allows(bundle, user: user, write: true, search: false) { return true }
        guard let folder = metadata(of: url.deletingLastPathComponent()) else { return false }
        if !allows(folder, user: user, write: true, search: true) { return true }
        return folder.st_mode & S_ISVTX != 0 && bundle.st_uid != user && folder.st_uid != user
    }

    private static func metadata(of url: URL) -> stat? {
        var metadata = stat()
        let found = url.withUnsafeFileSystemRepresentation { path in
            path.map { lstat($0, &metadata) == 0 } ?? false
        }
        return found ? metadata : nil
    }

    // Applies the owner bits to the owner, the group bits to group members, and the other bits to
    // everyone else, as the kernel does.
    private static func allows(_ metadata: stat, user: uid_t, write: Bool, search: Bool) -> Bool {
        let (writeBit, searchBit): (mode_t, mode_t) =
            if metadata.st_uid == user { (S_IWUSR, S_IXUSR) }
            else if isMember(of: metadata.st_gid) { (S_IWGRP, S_IXGRP) }
            else { (S_IWOTH, S_IXOTH) }
        let needed = (write ? writeBit : 0) | (search ? searchBit : 0)
        return metadata.st_mode & needed == needed
    }

    // Asks Directory Services, which, like the kernel, counts nested groups and more than the 16
    // groups getgroups(2) reports. The group list of the process is the fallback.
    private static func isMember(of group: gid_t) -> Bool {
        if group == getegid() { return true }
        var userID = UUID().uuid
        var groupID = UUID().uuid
        var result: Int32 = 0
        let resolved = withUnsafeMutableBytes(of: &userID) { userBytes in
            withUnsafeMutableBytes(of: &groupID) { groupBytes in
                let user = userBytes.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let target = groupBytes.baseAddress!.assumingMemoryBound(to: UInt8.self)
                return mbr_uid_to_uuid(geteuid(), user) == 0
                    && mbr_gid_to_uuid(group, target) == 0
                    && mbr_check_membership(user, target, &result) == 0
            }
        }
        if resolved { return result != 0 }
        let count = getgroups(0, nil)
        guard count > 0 else { return false }
        var groups = [gid_t](repeating: 0, count: Int(count))
        let filled = getgroups(count, &groups)
        return filled > 0 && groups.prefix(Int(filled)).contains(group)
    }

    func scan(_ location: URL) throws -> UninstallReview {
        try scan(location, library: library)
    }

    func scan(_ location: URL, library: URL?) throws -> UninstallReview {
        let app = try application(at: location)
        var sizeReader = SizeReader()
        var items = [makeItem(app.url, kind: .application, stamp: app.stamp,
                              match: .bundle, sizeReader: &sizeReader)]
        try Task.checkCancellation()
        guard let library else { return UninstallReview(app: app, items: items) }
        var seen = Set<String>([app.url.path])
        let appZapData = library.appending(path: ZapHistory.supportPath, directoryHint: .isDirectory)

        func add(_ directory: String, _ name: String, _ kind: ReviewItem.Kind, match: ReviewItem.Match = .bundle) {
            guard !Task.isCancelled, isSingleComponent(name) else { return }
            let root = library.appending(path: directory, directoryHint: .isDirectory)
            let url = root.appending(path: name, directoryHint: .notDirectory)
            guard let stamp = FileStamp(url), stamp.canReview,
                  url.resolvingSymlinksInPath().path == url.path,
                  !isInside(app.url, root: url.path),
                  !isInside(url, root: app.url.path),
                  !isInside(appZapData, root: url.path),
                  seen.insert(url.path).inserted else { return }
            items.append(makeItem(url, kind: kind, stamp: stamp, match: match, sizeReader: &sizeReader))
        }

        if let identifier = app.bundleIdentifier {
            add("Application Support", identifier, .support)
            add("Preferences", identifier + ".plist", .preferences)
            add("Preferences", identifier + ".plist.lockfile", .preferences)
            add("Caches", identifier, .caches)
            add("Saved Application State", identifier + ".savedState", .savedState)
            add("Containers", identifier, .container)
            add("Application Scripts", identifier, .scripts)
            add("Logs", identifier, .logs)
            add("WebKit", identifier, .webData)
            add("HTTPStorages", identifier, .webData)
            add("HTTPStorages", identifier + ".binarycookies", .webData)
            add("Cookies", identifier + ".binarycookies", .webData)

            let byHost = library.appending(path: "Preferences/ByHost", directoryHint: .isDirectory)
            if let files = try? FileManager.default.contentsOfDirectory(atPath: byHost.path) {
                let prefix = identifier + "."
                let suffix = ".plist"
                for file in files.sorted() where file.hasPrefix(prefix) && file.hasSuffix(suffix) {
                    let uuid = String(file.dropFirst(prefix.count).dropLast(suffix.count))
                    if UUID(uuidString: uuid) != nil {
                        add("Preferences/ByHost", file, .preferences)
                    }
                }
            }
        }

        let names = [app.name, app.url.deletingPathExtension().lastPathComponent]
        for name in names {
            add("Application Support", name, .support, match: .name)
            add("Caches", name, .caches, match: .name)
            add("Logs", name, .logs, match: .name)
        }
        try Task.checkCancellation()
        for group in appGroups(for: app.url) {
            add("Group Containers", group, .sharedContainer, match: .sharedGroup)
            add("Application Scripts", group, .scripts, match: .sharedGroup)
        }
        try Task.checkCancellation()
        items += systemItems(for: app, userLibrary: library, seen: &seen, sizeReader: &sizeReader)
        try Task.checkCancellation()
        return UninstallReview(app: app, items: items)
    }

    // Background items, helper tools, shared Library folders, and installer receipts. Exact links
    // to the app are selected by default: helpers it declares in SMPrivilegedExecutables, launchd
    // jobs that name its bundle identifier or run a program inside it, the helper tools those jobs
    // run, and receipts of packages that installed it. Same-developer names are listed but not
    // selected, because they can belong to another app from that developer.
    private func systemItems(for app: InstalledApp, userLibrary: URL?, seen: inout Set<String>,
                             sizeReader: inout SizeReader) -> [ReviewItem] {
        var found: [ReviewItem] = []
        let appZapData = userLibrary?.appending(path: ZapHistory.supportPath, directoryHint: .isDirectory)

        func add(_ url: URL, _ kind: ReviewItem.Kind, _ match: ReviewItem.Match) {
            guard !Task.isCancelled, let stamp = FileStamp(url), stamp.canReview,
                  url.resolvingSymlinksInPath().path == url.path,
                  !isInside(app.url, root: url.path),
                  !isInside(url, root: app.url.path),
                  !isInside(ownBundle, root: url.path),
                  appZapData.map({ !isInside($0, root: url.path) }) ?? true,
                  seen.insert(url.path).inserted else { return }
            found.append(makeItem(url, kind: kind, stamp: stamp, match: match, sizeReader: &sizeReader))
        }
        func child(_ root: URL, _ name: String, directory: Bool = false) -> URL? {
            guard isSingleComponent(name) else { return nil }
            return root.appending(path: name, directoryHint: directory ? .isDirectory : .notDirectory)
        }

        let identifier = app.bundleIdentifier
        let helpers = Set(declaredHelpers(of: app.url))
        let developer = identifier.flatMap(developerPrefix)
        func namesApp(_ name: String?) -> Bool {
            guard let name, let identifier else { return false }
            return name == identifier || name.hasPrefix(identifier + ".") || helpers.contains(name)
        }
        func namesDeveloper(_ name: String?) -> Bool {
            guard let name, let developer else { return false }
            return name.hasPrefix(developer + ".")
        }

        // launchd jobs, user-level first.
        var jobFolders: [(URL, ReviewItem.Kind)] = []
        if let userLibrary {
            jobFolders.append((userLibrary.appending(path: "LaunchAgents", directoryHint: .isDirectory), .launchAgent))
        }
        if let systemLibrary {
            jobFolders.append((systemLibrary.appending(path: "LaunchAgents", directoryHint: .isDirectory), .launchAgent))
            jobFolders.append((systemLibrary.appending(path: "LaunchDaemons", directoryHint: .isDirectory), .launchDaemon))
        }
        var exactPrograms: [String] = []
        var developerPrograms: [String] = []
        for (folder, kind) in jobFolders {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for file in files.sorted() where file.hasSuffix(".plist") {
                guard let url = child(folder, file) else { continue }
                let job = LaunchJob(url)
                let stem = String(file.dropLast(".plist".count))
                let runsInsideApp = job.programs.contains { isInside(URL(filePath: $0), root: app.url.path) }
                if namesApp(stem) || namesApp(job.label) || runsInsideApp ||
                    (identifier.map { job.associatedBundleIdentifiers.contains($0) } ?? false) {
                    add(url, kind, .bundle)
                    exactPrograms += job.programs
                } else if namesDeveloper(stem) || namesDeveloper(job.label) {
                    add(url, kind, .developer)
                    developerPrograms += job.programs
                }
            }
        }

        guard let systemLibrary else { return found }
        let tools = systemLibrary.appending(path: "PrivilegedHelperTools", directoryHint: .isDirectory)
        let toolNames = (try? FileManager.default.contentsOfDirectory(atPath: tools.path)) ?? []
        func runs(_ programs: [String], _ url: URL) -> Bool {
            programs.contains { URL(filePath: $0).standardizedFileURL.path == url.path }
        }
        for name in toolNames.sorted() {
            guard let url = child(tools, name) else { continue }
            if namesApp(name) || runs(exactPrograms, url) {
                add(url, .helperTool, .bundle)
            } else if namesDeveloper(name) || runs(developerPrograms, url) {
                add(url, .helperTool, .developer)
            }
        }

        let support = systemLibrary.appending(path: "Application Support", directoryHint: .isDirectory)
        if let identifier {
            for (folder, name, kind, directory) in [
                ("Application Support", identifier, ReviewItem.Kind.support, true),
                ("Caches", identifier, .caches, true),
                ("Preferences", identifier + ".plist", .preferences, false),
                ("Logs", identifier, .logs, true),
            ] {
                if let url = child(systemLibrary.appending(path: folder, directoryHint: .isDirectory), name,
                                   directory: directory) {
                    add(url, kind, .bundle)
                }
            }
        }
        for name in Set([app.name, app.url.deletingPathExtension().lastPathComponent]).sorted() {
            for (folder, kind) in [("Application Support", ReviewItem.Kind.support), ("Caches", .caches), ("Logs", .logs)] {
                if let url = child(systemLibrary.appending(path: folder, directoryHint: .isDirectory), name,
                                   directory: true) {
                    add(url, kind, .name)
                }
            }
        }
        // The top-level support folder that holds the program of a matched job, such as an updater.
        for program in exactPrograms where isInside(URL(filePath: program), root: support.path) {
            let relative = URL(filePath: program).standardizedFileURL.path.dropFirst(support.path.count + 1)
            if let first = relative.split(separator: "/").first.map(String.init),
               let url = child(support, first, directory: true) {
                add(url, .support, .backgroundProgram)
            }
        }

        for receipt in receipts?.receipts(installing: app.url) ?? [] {
            add(receipt.url, .receipt, receipt.installsOtherApps ? .sharedPackage : .bundle)
        }
        return found
    }

    // Labels the app declares for helpers it installs with SMJobBless. Each one names a launchd job
    // in /Library/LaunchDaemons and a tool in /Library/PrivilegedHelperTools.
    private func declaredHelpers(of url: URL) -> [String] {
        let info = url.appending(path: "Contents/Info.plist", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: info),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let helpers = plist["SMPrivilegedExecutables"] as? [String: Any] else { return [] }
        return helpers.keys.filter(isBundleIdentifier).sorted()
    }

    // The bundle identifier without its last component, when that leaves a developer's own
    // prefix: us.zoom.xos gives us.zoom. Apple's prefix is left out, because macOS uses it.
    private func developerPrefix(_ identifier: String) -> String? {
        let parts = identifier.split(separator: ".")
        guard parts.count >= 3 else { return nil }
        let prefix = parts.dropLast().joined(separator: ".")
        return prefix.lowercased().hasPrefix("com.apple") ? nil : prefix
    }

    private func makeItem(_ url: URL, kind: ReviewItem.Kind, stamp: FileStamp,
                          match: ReviewItem.Match, sizeReader: inout SizeReader) -> ReviewItem {
        let size = sizeReader.measure(url, directory: stamp.isDirectory)
        return ReviewItem(url: url, kind: kind, stamp: stamp, match: match,
                          bytes: size.bytes, sizeIsPartial: size.partial,
                          requiresAdministrator: kind == .receipt || Self.requiresAdministrator(at: url))
    }

    private func isInside(_ url: URL, root: String) -> Bool {
        let path = url.path.lowercased()
        let root = root.lowercased()
        return path == root || path.hasPrefix(root + "/")
    }

    private func isSingleComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    private func isBundleIdentifier(_ name: String) -> Bool {
        isSingleComponent(name) && name.utf8.allSatisfy { value in
            (65...90).contains(value) || (97...122).contains(value) ||
            (48...57).contains(value) || value == 45 || value == 46
        }
    }

    private func appGroups(for url: URL) -> [String] {
        let noFlags = SecCSFlags(rawValue: 0)
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, noFlags, &code) == errSecSuccess,
              let code else { return [] }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let entitlements = (information as? [String: Any])?[kSecCodeInfoEntitlementsDict as String]
                as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
            return []
        }
        return groups.filter(isBundleIdentifier).sorted()
    }
}

private struct SizeReader {
    private var remainingEntries = 18_000
    private let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey]

    mutating func measure(_ url: URL, directory: Bool) -> (bytes: Int64, partial: Bool) {
        if !directory {
            let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            return (Int64(size ?? 0), size == nil)
        }
        guard remainingEntries > 0 else { return (0, true) }

        final class ReadStatus {
            var partial = false
        }
        let status = ReadStatus()
        guard let contents = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: Array(keys), errorHandler: { _, _ in
                status.partial = true
                return true
            }
        ) else { return (0, true) }

        var bytes: Int64 = 0
        while let child = contents.nextObject() as? URL {
            guard remainingEntries > 0, !Task.isCancelled else { return (bytes, true) }
            remainingEntries -= 1
            guard let values = try? child.resourceValues(forKeys: keys) else {
                status.partial = true
                continue
            }
            if values.isDirectory != true, values.isSymbolicLink != true {
                bytes += Int64(values.fileSize ?? 0)
            }
        }
        return (bytes, status.partial)
    }
}

struct TrashResult: Sendable {
    struct Failure: Sendable {
        let item: ReviewItem
        let reason: String
    }

    var moved: [ReviewItem] = []
    var failures: [Failure] = []
    var skipped: [ReviewItem] = []
    var historyError: String?
    // Set when AppZap could not move the application: root could not move it, the administrator
    // step could not run (the Trash changed, the app is on another disk, the password request
    // failed), or macOS refused a move the user's permissions allow (App Management). The zap waits
    // for Finder to move the application before AppZap moves its related files. Finder asks for an
    // administrator password only in the first two cases.
    var handoff: FinderHandoff?
}

// Holds an event-only descriptor for an item so AppZap can ask macOS where the item went after
// Finder moves it, even if Finder renamed it or put it in another volume's Trash.
final class ItemTracker: Sendable {
    private let descriptor: Int32

    init?(_ url: URL, stamp: FileStamp) {
        let opened = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard opened >= 0 else { return nil }
        var metadata = stat()
        guard fstat(opened, &metadata) == 0, FileStamp(metadata).isSameItem(as: stamp) else {
            close(opened)
            return nil
        }
        descriptor = opened
    }

    deinit { close(descriptor) }

    // The item's current path, or nil if macOS no longer has one for it.
    var currentURL: URL? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let result = buffer.withUnsafeMutableBufferPointer { fcntl(descriptor, F_GETPATH, $0.baseAddress!) }
        guard result != -1 else { return nil }
        return buffer.withUnsafeBufferPointer { path in
            URL(fileURLWithFileSystemRepresentation: path.baseAddress!, isDirectory: false, relativeTo: nil)
        }
    }
}

struct FinderHandoff: Sendable {
    enum Status: Equatable, Sendable {
        case waiting
        // The app is in a Trash folder (with its location), or it was deleted (nil).
        case moved(to: URL?)
        // The app left its folder but did not go to a Trash folder, or AppZap could not tell where it went.
        case movedElsewhere(URL?)
        case replaced
    }

    fileprivate(set) var entry: ZapHistoryEntry
    let items: [ReviewItem]
    let index: Int
    let reason: String
    let trashFolder: URL?
    let tracker: ItemTracker?

    var application: ReviewItem { items[index] }
    // The items still to move after the app. An administrator step may already have moved some.
    var remaining: [ReviewItem] {
        items.indices.dropFirst(index + 1).filter { !entry.items[$0].outcome.isDone }.map { items[$0] }
    }
    // Items that the zap already moved before the handoff.
    var alreadyMoved: [ReviewItem] {
        items.indices.dropFirst(index + 1).filter { entry.items[$0].outcome.isDone }.map { items[$0] }
    }

    var status: Status {
        switch FileStamp.lookup(application.url) {
        case .found(let current):
            return current.isSameItem(as: application.stamp) ? .waiting : .replaced
        case .unknown:
            return .waiting
        case .missing:
            guard let tracker else {
                let found = AppTrash.trashedCopy(of: application, in: trashFolder)
                return found.map { .moved(to: $0) } ?? .movedElsewhere(nil)
            }
            // After a deletion, macOS reports no path or the last one the item had.
            guard let current = tracker.currentURL else { return .moved(to: nil) }
            let stillThere = switch FileStamp.lookup(current) {
            case .found(let stamp): stamp.isSameItem(as: application.stamp)
            case .missing: false
            // A path AppZap cannot read is judged by where it is.
            case .unknown: true
            }
            guard stillThere else { return .moved(to: nil) }
            return AppTrash.isInTrash(current, trashFolder: trashFolder) ? .moved(to: current) : .movedElsewhere(current)
        }
    }
}

enum AppTrash {
    typealias Mover = @Sendable (URL) throws -> URL?

    static let systemTrash: Mover = { url in
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        return destination as URL?
    }

    // trashFolder is the user's Trash. Items the user cannot move go into a new folder there, moved
    // as root after one administrator password, and AppZap looks there for an app that Finder moved.
    static func move(_ items: [ReviewItem], app: InstalledApp, trashFolder: URL?,
                     history: ZapHistory = ZapHistory(), trash: Mover = systemTrash,
                     admin: AdminMove = .system) -> TrashResult {
        let orderedItems = items.filter { $0.kind == .application } + items.filter { $0.kind != .application }
        guard !orderedItems.isEmpty else { return TrashResult() }
        return process(ZapHistoryEntry(app: app, items: orderedItems), items: orderedItems, from: 0,
                       trashFolder: trashFolder, history: history, trash: trash, admin: admin)
    }

    // Continues a zap after Finder moved the application. Call it only when the handoff status is `.moved`.
    static func resume(_ handoff: FinderHandoff, destination: URL?, history: ZapHistory = ZapHistory(),
                       trash: Mover = systemTrash, admin: AdminMove = .system) -> TrashResult {
        var entry = handoff.entry
        record(handoff.application, movedTo: destination, in: handoff.trashFolder, at: handoff.index,
               outcome: .movedInFinder, entry: &entry)
        var result = process(entry, items: handoff.items, from: handoff.index + 1,
                             trashFolder: handoff.trashFolder, history: history, trash: trash, admin: admin)
        result.moved.insert(handoff.application, at: 0)
        return result
    }

    // Ends a handoff without moving anything else. If Finder already moved the app, the history says
    // so. Returns a history error, if any.
    static func cancel(_ handoff: FinderHandoff, status: FinderHandoff.Status? = nil, reason: String? = nil,
                       history: ZapHistory = ZapHistory()) -> String? {
        var entry = handoff.entry
        if case .moved(let destination) = status ?? handoff.status {
            record(handoff.application, movedTo: destination, in: handoff.trashFolder, at: handoff.index,
                   outcome: .movedInFinder, entry: &entry)
        } else {
            entry.items[handoff.index].outcome = .failed
            entry.items[handoff.index].errorMessage = reason ?? handoff.reason
        }
        for index in entry.items.indices.dropFirst(handoff.index + 1) where !entry.items[index].outcome.isDone {
            entry.items[index].outcome = .skipped
        }
        do {
            try history.save(entry)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // An item in the Trash folder under its original name, with the same identity.
    static func trashedCopy(of item: ReviewItem, in folder: URL?) -> URL? {
        guard let folder else { return nil }
        let candidate = folder.appending(path: item.url.lastPathComponent,
                                         directoryHint: item.stamp.isDirectory ? .isDirectory : .notDirectory)
        guard let stamp = FileStamp(candidate), stamp.isSameItem(as: item.stamp) else { return nil }
        return candidate
    }

    // The user's Trash folder, or a volume's .Trashes folder. `url` is a real path, as F_GETPATH
    // returns it, so the Trash folder is compared by its real path too.
    static func isInTrash(_ url: URL, trashFolder: URL?) -> Bool {
        if let trashFolder, url.path.hasPrefix(realPath(trashFolder) + "/") { return true }
        let components = url.pathComponents
        return components.contains(".Trashes") || components.contains(".Trash")
    }

    // Unlike URL.resolvingSymlinksInPath, realpath keeps the /private prefix of /var and /tmp.
    static func realPath(_ url: URL) -> String {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path, let resolved = realpath(path, nil) else { return url.path }
            defer { free(resolved) }
            return String(decoding: UnsafeRawBufferPointer(start: resolved, count: strlen(resolved)), as: UTF8.self)
        }
    }

    static func isPermissionDenied(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        while let error = current {
            switch (error.domain, error.code) {
            case (NSCocoaErrorDomain, NSFileWriteNoPermissionError),
                 (NSCocoaErrorDomain, NSFileReadNoPermissionError),
                 (NSPOSIXErrorDomain, Int(EACCES)),
                 (NSPOSIXErrorDomain, Int(EPERM)),
                 (NSOSStatusErrorDomain, -5000): // afpAccessDenied
                return true
            default:
                current = error.userInfo[NSUnderlyingErrorKey] as? NSError
            }
        }
        return false
    }

    private static func record(_ application: ReviewItem, movedTo destination: URL?, in trashFolder: URL?,
                               at index: Int, outcome: ZapHistoryEntry.Item.Outcome,
                               entry: inout ZapHistoryEntry) {
        entry.items[index].outcome = outcome
        entry.items[index].errorMessage = nil
        let located = destination ?? trashedCopy(of: application, in: trashFolder)
        if let located, let stamp = FileStamp(located), stamp.isSameItem(as: application.stamp) {
            entry.items[index].trashPath = located.path
            entry.items[index].trashStamp = stamp
        }
    }

    // How an item fared in an administrator move. retryInFinder: Finder may still move the app,
    // because the failure was not the user's choice and the app did not change.
    private enum AdminResult {
        case moved(URL)
        case forgotten(URL?)
        case failed(String, retryInFinder: Bool)
        case canceled
        case notAttempted
    }

    private enum ApplicationStep {
        case moved
        case stop(String)
        case handOff(String)
    }

    // Why the item can no longer be moved as scanned, or nil if it is unchanged.
    private static func changeReason(_ item: ReviewItem) -> String? {
        guard item.url.resolvingSymlinksInPath().path == item.url.path, FileStamp(item.url) == item.stamp else {
            if item.kind == .application, case .missing = FileStamp.lookup(item.url) {
                return UninstallError.missingApplication.localizedDescription
            }
            return UninstallError.changedItem.localizedDescription
        }
        return nil
    }

    private static func process(_ start: ZapHistoryEntry, items: [ReviewItem], from first: Int,
                                trashFolder: URL?, history: ZapHistory, trash: Mover,
                                admin: AdminMove) -> TrashResult {
        var result = TrashResult()
        var entry = start
        do {
            try history.save(entry)
            // Items that an earlier step of this zap already moved, such as administrator moves made
            // before a Finder handoff, count as moved and are not tried again.
            var remaining: [Int] = []
            for index in items.indices.dropFirst(first) {
                if entry.items[index].outcome.isDone {
                    result.moved.append(items[index])
                } else {
                    remaining.append(index)
                }
            }

            // The application goes first. If it does not reach the Trash, its files stay in place.
            if let index = remaining.first, items[index].kind == .application {
                remaining.removeFirst()
                let item = items[index]
                if case .missing = FileStamp.lookup(item.url), let trashed = trashedCopy(of: item, in: trashFolder) {
                    // The user may have moved the app to the Trash in Finder after the scan.
                    record(item, movedTo: trashed, in: trashFolder, at: index, outcome: .alreadyInTrash,
                           entry: &entry)
                    result.moved.append(item)
                    try history.save(entry)
                } else {
                    entry.items[index].outcome = .moving
                    try history.save(entry)
                    var step: ApplicationStep
                    var asAdministrator = false
                    if let reason = changeReason(item) {
                        step = .stop(reason)
                    } else if admin.needsAdministrator(item) {
                        step = .handOff("")
                        asAdministrator = true
                    } else {
                        do {
                            let trashURL = try trash(item.url)
                            result.moved.append(item)
                            entry.items[index].outcome = .moved
                            entry.items[index].trashPath = trashURL?.path
                            entry.items[index].trashStamp = trashURL.flatMap { FileStamp($0) }
                            step = .moved
                        } catch {
                            // The permissions allow the move, so macOS itself refused it, for example
                            // through App Management. Finder can ask the user about it.
                            step = isPermissionDenied(error) ? .handOff(error.localizedDescription)
                                : .stop(error.localizedDescription)
                        }
                    }
                    // Only an administrator can move the app: move it as root, with the other items
                    // that need root, after one password. Finder is the fallback.
                    if asAdministrator {
                        let batch = [index] + remaining.filter { admin.needsAdministrator(items[$0]) }
                        for later in batch { entry.items[later].outcome = .moving }
                        try history.save(entry)
                        let results = runAdministrator(batch, items: items, appName: entry.appName,
                                                       trashFolder: trashFolder, admin: admin)
                        switch results[index] ?? .notAttempted {
                        case .moved, .forgotten:
                            apply(results, to: batch, items: items, entry: &entry, result: &result)
                            remaining.removeAll { batch.contains($0) }
                            step = .moved
                        case .canceled:
                            step = .stop(UninstallError.canceledPassword.localizedDescription)
                        case .failed(let reason, let retryInFinder):
                            step = retryInFinder ? .handOff(reason) : .stop(reason)
                        case .notAttempted:
                            step = .handOff(UninstallError.unconfirmedMove.localizedDescription)
                        }
                        // Record whatever else the step moved, even when the app did not move.
                        if case .moved = step {} else {
                            let done = batch.dropFirst().filter { later in
                                switch results[later] {
                                case .moved, .forgotten: true
                                default: false
                                }
                            }
                            apply(results, to: done, items: items, entry: &entry, result: &result)
                            remaining.removeAll { done.contains($0) }
                        }
                        for later in batch.dropFirst() where entry.items[later].outcome == .moving {
                            entry.items[later].outcome = .queued
                        }
                    }
                    switch step {
                    case .moved:
                        try history.save(entry)
                    case .stop(let reason):
                        result.failures.append(.init(item: item, reason: reason))
                        entry.items[index].outcome = .failed
                        entry.items[index].errorMessage = reason
                        result.skipped = remaining.map { items[$0] }
                        for later in remaining { entry.items[later].outcome = .skipped }
                        try history.save(entry)
                        return result
                    case .handOff(let reason):
                        // Root could not move the app, the administrator step could not run, or macOS
                        // refused a move the user's permissions allow. Finder can move it, asking for
                        // a password itself when one is needed.
                        entry.items[index].outcome = .awaitingFinder
                        entry.items[index].errorMessage = reason
                        try history.save(entry)
                        result.handoff = FinderHandoff(entry: entry, items: items, index: index, reason: reason,
                                                       trashFolder: trashFolder,
                                                       tracker: ItemTracker(item.url, stamp: item.stamp))
                        return result
                    }
                }
            }

            // Items that need root go in one batch, after one password. The rest move one by one.
            let batch = remaining.filter { admin.needsAdministrator(items[$0]) }
            if !batch.isEmpty {
                for index in batch { entry.items[index].outcome = .moving }
                try history.save(entry)
                let results = runAdministrator(batch, items: items, appName: entry.appName,
                                               trashFolder: trashFolder, admin: admin)
                apply(results, to: batch, items: items, entry: &entry, result: &result)
                try history.save(entry)
            }
            for index in remaining where !batch.contains(index) {
                let item = items[index]
                entry.items[index].outcome = .moving
                try history.save(entry)
                do {
                    if let reason = changeReason(item) { throw MoveFailure(reason: reason) }
                    if item.kind == .launchAgent { admin.stopUserJob(item.url) }
                    let trashURL = try trash(item.url)
                    result.moved.append(item)
                    entry.items[index].outcome = .moved
                    entry.items[index].trashPath = trashURL?.path
                    entry.items[index].trashStamp = trashURL.flatMap { FileStamp($0) }
                } catch {
                    let reason = error.localizedDescription
                    result.failures.append(.init(item: item, reason: reason))
                    entry.items[index].outcome = .failed
                    entry.items[index].errorMessage = reason
                }
                try history.save(entry)
            }
        } catch {
            result.historyError = error.localizedDescription
            let attempted = Set(result.moved.map(\.id) + result.failures.map { $0.item.id })
            result.skipped = items.dropFirst(first).filter { !attempted.contains($0.id) }
        }
        return result
    }

    private struct MoveFailure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    // Records the results of an administrator move in the history entry and the zap result.
    private static func apply(_ results: [Int: AdminResult], to batch: [Int], items: [ReviewItem],
                              entry: inout ZapHistoryEntry, result: inout TrashResult) {
        for index in batch {
            let item = items[index]
            switch results[index] ?? .notAttempted {
            case .moved(let destination):
                result.moved.append(item)
                entry.items[index].outcome = .moved
                entry.items[index].errorMessage = nil
                entry.items[index].trashPath = destination.path
                entry.items[index].trashStamp = FileStamp(destination)
            case .forgotten(let copy):
                result.moved.append(item)
                entry.items[index].outcome = .forgotten
                entry.items[index].errorMessage = nil
                entry.items[index].trashPath = copy?.path
                entry.items[index].trashStamp = copy.flatMap { FileStamp($0) }
            case .failed(let reason, _):
                result.failures.append(.init(item: item, reason: reason))
                entry.items[index].outcome = .failed
                entry.items[index].errorMessage = reason
            case .canceled:
                let reason = UninstallError.canceledPassword.localizedDescription
                result.failures.append(.init(item: item, reason: reason))
                entry.items[index].outcome = .failed
                entry.items[index].errorMessage = reason
            case .notAttempted:
                result.skipped.append(item)
                entry.items[index].outcome = .skipped
            }
        }
    }

    // Moves the items as root into a new folder in the Trash, after one administrator password,
    // and checks each result on disk.
    private static func runAdministrator(_ batch: [Int], items: [ReviewItem], appName: String,
                                         trashFolder: URL?, admin: AdminMove) -> [Int: AdminResult] {
        var results: [Int: AdminResult] = [:]
        func failAll(_ error: UninstallError) -> [Int: AdminResult] {
            for index in batch where results[index] == nil {
                results[index] = .failed(error.localizedDescription, retryInFinder: true)
            }
            return results
        }
        guard let trashFolder, let trashStamp = trashStamp(trashFolder) else { return failAll(.missingTrash) }

        var used = Set<String>()
        var planned: [(index: Int, name: String)] = []
        var arguments: [String] = []
        for index in batch {
            let item = items[index]
            if let reason = changeReason(item) {
                results[index] = .failed(reason, retryInFinder: false)
                if item.kind == .application { return results }
                continue
            }
            let isReceipt = item.kind == .receipt
            let source = isReceipt ? item.url.deletingPathExtension().lastPathComponent : item.url.lastPathComponent
            // The script reaches an item through its folder's device and inode. A receipt is copied,
            // not moved, so it can be on another disk than the Trash.
            var parent = ""
            if isReceipt {
                if !AdminMove.isPackageIdentifier(source) {
                    results[index] = .failed(UninstallError.changedItem.localizedDescription, retryInFinder: false)
                    continue
                }
            } else {
                if item.stamp.device != trashStamp.device {
                    results[index] = .failed(UninstallError.otherDisk.localizedDescription, retryInFinder: true)
                    if item.kind == .application { return results }
                    continue
                }
                guard let folder = FileStamp(item.url.deletingLastPathComponent()), folder.isDirectory,
                      folder.device == item.stamp.device else {
                    results[index] = .failed(UninstallError.changedItem.localizedDescription, retryInFinder: false)
                    if item.kind == .application { return results }
                    continue
                }
                parent = "\(folder.device):\(folder.inode)"
            }
            let operation = switch item.kind {
            case .application: "app"
            case .receipt: "receipt"
            case .launchDaemon: "daemon"
            case .launchAgent: "agent"
            default: "item"
            }
            let name = reserveName(for: item, used: &used)
            planned.append((index, name))
            arguments += [operation, parent, source, name, "\(item.stamp.device):\(item.stamp.inode)"]
        }
        guard !planned.isEmpty else { return results }

        guard let folderName = newFolderName(for: appName, in: trashFolder) else { return failAll(.missingTrash) }
        let folder = trashFolder.appending(path: folderName, directoryHint: .isDirectory)
        arguments = [String(getuid()), "\(trashStamp.device):\(trashStamp.inode)", trashFolder.path, folderName]
            + arguments

        let plannedItems = planned.map { items[$0.index] }
        let request = AdminMove.Request(prompt: prompt(for: plannedItems, appName: appName),
                                        script: admin.script, arguments: arguments, folder: folder)
        let outcome = admin.run(request)

        // What is on disk decides. The script stops after an app it could not move, so the items
        // after it were not tried.
        let trashChanged = FileStamp(trashFolder).map { !$0.isSameItem(as: trashStamp) } ?? true
        var applicationStayed = false
        for (position, plan) in planned.enumerated() {
            let item = items[plan.index]
            if item.kind == .receipt {
                let copy = folder.appending(path: plan.name + ".plist", directoryHint: .notDirectory)
                if case .missing = FileStamp.lookup(item.url) {
                    results[plan.index] = .forgotten(FileStamp(copy) == nil ? nil : copy)
                    continue
                }
            } else {
                let destination = folder.appending(path: plan.name,
                                                   directoryHint: item.stamp.isDirectory ? .isDirectory : .notDirectory)
                // The original path may hold something new by now, such as a bundle an updater put back.
                if let stamp = FileStamp(destination), stamp.isSameItem(as: item.stamp),
                   !(FileStamp(item.url)?.isSameItem(as: item.stamp) ?? false) {
                    results[plan.index] = .moved(destination)
                    continue
                }
                if position == 0 && item.kind == .application { applicationStayed = true }
            }
            switch outcome {
            case .canceled:
                results[plan.index] = .canceled
            case .failed(let message):
                results[plan.index] = .failed(message, retryInFinder: true)
            case .unfinished(let message):
                results[plan.index] = .failed(message, retryInFinder: false)
            case .finished:
                if applicationStayed && position > 0 {
                    results[plan.index] = .notAttempted
                } else if trashChanged {
                    results[plan.index] = .failed(UninstallError.missingTrash.localizedDescription, retryInFinder: true)
                } else if let reason = changeReason(item) {
                    results[plan.index] = .failed(reason, retryInFinder: false)
                } else if item.kind == .receipt {
                    results[plan.index] = .failed("macOS could not forget this installer receipt.", retryInFinder: false)
                } else {
                    results[plan.index] = .failed("The administrator step did not move this item.", retryInFinder: true)
                }
            }
        }
        return results
    }

    // A name for the new Trash folder that nothing in the Trash uses yet, such as "Zoom (AppZap)" or
    // "Zoom (AppZap 2)". Nil when AppZap cannot look in the Trash.
    private static func newFolderName(for appName: String, in trashFolder: URL) -> String? {
        var base = appName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if base.isEmpty { base = "App" }
        // File names hold at most 255 UTF-16 code units; leave room for " (AppZap 1000)".
        while base.utf16.count > 200 { base.removeLast() }
        for number in 1...1000 {
            let name = number == 1 ? base + " (AppZap)" : base + " (AppZap \(number))"
            switch FileStamp.lookup(trashFolder.appending(path: name)) {
            case .missing: return name
            case .found: continue
            case .unknown: return nil
            }
        }
        return nil
    }

    // The Trash folder's identity, creating the folder if it does not exist yet. It must be a real
    // folder, not a link.
    private static func trashStamp(_ folder: URL) -> FileStamp? {
        if case .missing = FileStamp.lookup(folder) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
        }
        guard let stamp = FileStamp(folder), stamp.isDirectory else { return nil }
        return stamp
    }

    // A name in the new Trash folder that no other item in the batch uses. A receipt takes two
    // names, for its property list and its bill of materials.
    private static func reserveName(for item: ReviewItem, used: inout Set<String>) -> String {
        let isReceipt = item.kind == .receipt
        let original = isReceipt ? item.url.deletingPathExtension().lastPathComponent : item.url.lastPathComponent
        let pathExtension = isReceipt ? "" : (original as NSString).pathExtension
        let stem = pathExtension.isEmpty ? original : (original as NSString).deletingPathExtension
        var number = 1
        while true {
            let candidate = number == 1 ? original
                : pathExtension.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(pathExtension)"
            let names = isReceipt ? [candidate + ".plist", candidate + ".bom"] : [candidate]
            // The startup disk usually ignores case in file names.
            if names.allSatisfy({ !used.contains($0.lowercased()) }) {
                names.forEach { used.insert($0.lowercased()) }
                return candidate
            }
            number += 1
        }
    }

    // The text of the password dialog.
    static func prompt(for items: [ReviewItem], appName: String) -> String {
        let includesApp = items.contains { $0.kind == .application }
        let receipts = items.filter { $0.kind == .receipt }.count
        let files = items.count - receipts - (includesApp ? 1 : 0)
        var moves: [String] = []
        if includesApp { moves.append(appName) }
        if files > 0 {
            let noun = files == 1 ? "file" : "files"
            moves.append(includesApp ? "\(files) of its \(noun)" : "\(files) \(noun) of \(appName)")
        }
        var text = "AppZap wants to "
        if !moves.isEmpty { text += "move " + moves.joined(separator: " and ") + " to the Trash" }
        if receipts > 0 {
            if !moves.isEmpty { text += " and " }
            text += "remove \(receipts) installer \(receipts == 1 ? "receipt" : "receipts")"
            if moves.isEmpty { text += " of \(appName)" }
        }
        return text + "."
    }
}

// The parts of a launchd property list that tie a job to an app. Property lists that only root can
// read leave every field empty, so the file name decides.
struct LaunchJob {
    var label: String?
    var programs: [String] = []
    var associatedBundleIdentifiers: [String] = []

    init(_ url: URL) {
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return }
        label = plist["Label"] as? String
        if let program = plist["Program"] as? String { programs.append(program) }
        if let first = (plist["ProgramArguments"] as? [Any])?.first as? String { programs.append(first) }
        switch plist["AssociatedBundleIdentifiers"] {
        case let one as String: associatedBundleIdentifiers = [one]
        case let many as [Any]: associatedBundleIdentifiers = many.compactMap { $0 as? String }
        default: break
        }
    }
}

// Installer receipts in /private/var/db/receipts. A receipt records where a package installed its
// files, relative to an install location; `pkgutil --file-info` misses packages whose location is
// a folder such as Applications, so AppZap reads the receipts and their file lists directly.
struct PackageReceipts: Sendable {
    struct Receipt: Sendable {
        let identifier: String
        let url: URL
        let installsOtherApps: Bool
    }

    let directory: URL
    let listFiles: @Sendable (String) -> [String]?

    init(directory: URL = URL(filePath: "/private/var/db/receipts", directoryHint: .isDirectory),
         listFiles: @escaping @Sendable (String) -> [String]? = PackageReceipts.pkgutilFiles) {
        // The same form of the path that URL.resolvingSymlinksInPath gives, which drops /private,
        // so that the scanner's symbolic link check accepts receipt paths.
        self.directory = directory.standardizedFileURL.resolvingSymlinksInPath()
        self.listFiles = listFiles
    }

    func receipts(installing app: URL) -> [Receipt] {
        let appPath = app.standardizedFileURL.path
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var found: [Receipt] = []
        for file in files.sorted() where file.hasSuffix(".plist") && !file.hasPrefix("com.apple.") {
            let url = directory.appending(path: file, directoryHint: .notDirectory)
            guard let data = try? Data(contentsOf: url),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let identifier = plist["PackageIdentifier"] as? String,
                  identifier + ".plist" == file else { continue }
            let prefix = (plist["InstallPrefixPath"] as? String ?? "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let location = prefix.isEmpty ? "/" : "/" + prefix + "/"
            // Skips the file list of packages installed somewhere that cannot contain the app.
            guard appPath.hasPrefix(location) || location.hasPrefix(appPath + "/") else { continue }
            guard let paths = listFiles(identifier) else { continue }
            let installed = Set(paths.map { path in
                URL(filePath: location + path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))).standardizedFileURL.path
            })
            guard installed.contains(appPath) else { continue }
            // Other top-level app bundles. AppleDouble files such as ._Name.app are not apps.
            let otherApps = installed.contains { path in
                path.hasSuffix(".app") && path != appPath && !path.hasPrefix(appPath + "/")
                    && !path.contains(".app/") && !(path as NSString).lastPathComponent.hasPrefix("._")
            }
            found.append(Receipt(identifier: identifier, url: url, installsOtherApps: otherApps))
        }
        return found
    }

    @Sendable static func pkgutilFiles(_ identifier: String) -> [String]? {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/sbin/pkgutil")
        process.arguments = ["--files", identifier]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        // Splits the bytes, because a file name can end in a carriage return (the classic custom
        // icon file is named "Icon\r"), and Swift reads a carriage return and line feed as one
        // character.
        return data.split(separator: UInt8(ascii: "\n")).map { String(decoding: $0, as: UTF8.self) }
    }
}
