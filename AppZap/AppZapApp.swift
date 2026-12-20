import AppKit
import AVFAudio
import Observation
import Sparkle
import SwiftUI
import UniformTypeIdentifiers

@main
struct AppZapApp: App {
    @Environment(\.openWindow) private var openWindow
    @State private var workspace = Workspace()
    @StateObject private var updates = AppUpdates()

    var body: some Scene {
        Window("AppZap Uninstaller", id: "appzap") {
            WorkspaceView(workspace: workspace)
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) {
                if updates.isConfigured {
                    Button("Check for Updates…", action: updates.checkForUpdates)
                        .disabled(!updates.canCheckForUpdates || workspace.isBusy)
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("Choose App…") {
                    openWindow(id: "appzap")
                    workspace.openPicker()
                }
                .keyboardShortcut("o")
                .disabled(workspace.isBusy)
            }
            CommandGroup(after: .windowArrangement) {
                Button("Zap History") { openWindow(id: "history") }
                    .keyboardShortcut("y")
            }
        }

        Window("Zap History", id: "history") {
            ZapHistoryView(revision: workspace.historyRevision, reveal: workspace.reveal)
                .frame(minWidth: 670, minHeight: 385)
        }
        .defaultSize(width: 800, height: 510)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        Settings {
            AppZapSettings(workspace: workspace, updates: updates)
        }
    }
}

private struct AppZapSettings: View {
    @AppStorage("playZapSound") private var playZapSound = true
    let workspace: Workspace
    @ObservedObject var updates: AppUpdates

    var body: some View {
        Form {
            Section("Sound") {
                Toggle("Play a sound when zapping", isOn: $playZapSound)
                Button("Preview Zap Sound", action: workspace.previewSound)
            }
            if updates.isConfigured {
                Section("Software Update") {
                    Toggle("Automatically check for updates", isOn: Binding(
                        get: { updates.automaticallyChecksForUpdates },
                        set: updates.setAutomaticChecks
                    ))
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 400, height: updates.isConfigured ? 220 : 145)
    }
}

@MainActor
private final class AppUpdates: ObservableObject {
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticallyChecksForUpdates = false
    private let controller: SPUStandardUpdaterController?

    var isConfigured: Bool { controller != nil }

    init() {
        guard let publicKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: publicKey)?.count == 32 else {
            controller = nil
            return
        }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        self.controller = controller
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
        controller.updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automaticallyChecksForUpdates)
    }

    func checkForUpdates() {
        controller?.updater.checkForUpdates()
    }

    func setAutomaticChecks(_ enabled: Bool) {
        controller?.updater.automaticallyChecksForUpdates = enabled
    }
}

@MainActor
@Observable
final class Workspace {
    struct Completion {
        let appName: String
        let count: Int
    }

    // A zap that is waiting for the user to move the application in Finder.
    struct FinderWait {
        let appName: String
        let appURL: URL
        let remainingCount: Int
        // False when the file permissions allow the move but macOS blocked AppZap anyway, which
        // happens once App Management lists AppZap as not allowed. Finder then needs no password.
        let requiresAdministrator: Bool
        // Why AppZap could not move the app itself.
        let reason: String
    }

    private let scanner = UninstallScanner()
    private let sound = ZapSound()
    private var scanTask: Task<Void, Never>?
    private var picker: NSOpenPanel?

    private(set) var apps: [InstalledApp] = []
    private(set) var isLoadingApps = false
    private(set) var isZapping = false
    private(set) var zapPulse = 0
    private(set) var historyRevision = 0
    private(set) var scanningURL: URL?
    private(set) var review: UninstallReview?
    private(set) var completed: Completion?
    private(set) var notice: String?
    private(set) var failures: [URL: String] = [:]
    private(set) var finderWait: FinderWait?
    private var handoff: FinderHandoff?
    private var handoffTask: Task<Void, Never>?
    @ObservationIgnored private var terminationObserver: (any NSObjectProtocol)?
    var selection: Set<URL> = []

    var isBusy: Bool { isZapping || finderWait != nil }

    init() {
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.endFinderHandoff(reason: "AppZap quit before Finder moved the app.")
            }
        }
        // A crash or a forced quit can leave a zap waiting for Finder in the history.
        Task { [weak self] in
            let changed = await Task.detached(priority: .utility) {
                ZapHistory().resolveInterruptedHandoffs()
            }.value
            if changed { self?.historyRevision += 1 }
        }
    }

    var selectedItems: [ReviewItem] {
        review?.items.filter { selection.contains($0.id) } ?? []
    }

    var activeURL: URL? { scanningURL ?? review?.app.url }

    func refreshApps() async {
        guard !isLoadingApps else { return }
        isLoadingApps = true
        let service = scanner
        let installed = await Task.detached(priority: .utility) { service.installedApps() }.value
        apps = installed.filter { FileStamp($0.url) == $0.stamp }
        isLoadingApps = false
    }

    func openPicker() {
        guard !isBusy, picker == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose an application"
        panel.prompt = "Scan"
        panel.directoryURL = URL(filePath: "/Applications", directoryHint: .isDirectory)
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.resolvesAliases = true
        present(panel) { [weak self] url in self?.scan(url, fromOpenPanel: true) }
    }


    private func present(_ panel: NSOpenPanel, onSelection: @escaping (URL) -> Void) {
        picker = panel
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self, weak panel] response in
            let url = response == .OK ? panel?.url : nil
            self?.picker = nil
            if let url { onSelection(url) }
        }
        if let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.identifier?.rawValue == "appzap" }) {
            window.makeKeyAndOrderFront(nil)
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    func scan(_ location: URL, fromOpenPanel: Bool = false) {
        let service = scanner
        beginScan(location) { try service.scan(location) }
    }


    private func beginScan(_ location: URL, keepingSelection: Bool = false,
                           load: @escaping @Sendable () throws -> UninstallReview) {
        guard !isBusy else { return }
        let previousSelection = keepingSelection
            ? Dictionary(uniqueKeysWithValues: (review?.items ?? []).map { ($0.id, selection.contains($0.id)) })
            : [:]
        scanTask?.cancel()
        review = nil
        selection = []
        notice = nil
        completed = nil
        failures = [:]
        scanningURL = location.standardizedFileURL

        scanTask = Task {
            let work = Task.detached(priority: .userInitiated) { Result { try load() } }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            scanningURL = nil
            switch result {
            case .success(let review):
                self.review = review
                selection = Set(review.items.filter { previousSelection[$0.id] ?? $0.selectedByDefault }.map(\.id))
            case .failure(let error):
                notice = error.localizedDescription
            }
        }
    }

    func dismissReview() {
        guard !isZapping else { return }
        if handoff != nil { endFinderHandoff(reason: nil) }
        scanTask?.cancel()
        scanningURL = nil
        review = nil
        completed = nil
        notice = nil
        failures = [:]
        selection = []
    }

    func zap(playSound: Bool) {
        let items = selectedItems
        guard let review, !items.isEmpty, !isBusy else { return }
        let appURL = review.app.url
        let isRunning = NSWorkspace.shared.runningApplications.contains {
            $0.bundleURL?.standardizedFileURL.resolvingSymlinksInPath().path == appURL.path
        }
        guard !isRunning else {
            notice = "Quit \(review.app.name) before zapping its files."
            return
        }

        isZapping = true
        notice = nil
        failures = [:]
        let trashFolder = scanner.trash
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                return AppTrash.move(items, app: review.app, trashFolder: trashFolder)
            }.value
            isZapping = false
            if let handoff = result.handoff {
                // An administrator step may have moved some related files before the handoff.
                let movedIDs = Set(result.moved.map(\.id))
                if !movedIDs.isEmpty, var remaining = self.review {
                    remaining.items.removeAll { movedIDs.contains($0.id) }
                    self.review = remaining
                    selection.subtract(movedIDs)
                    historyRevision += 1
                }
                beginFinderHandoff(handoff, appName: review.app.name)
            } else {
                finish(result, review: review, playSound: playSound)
            }
        }
    }

    // AppZap could not move the app: root could not move it, the administrator step could not run
    // (for example because the app is on a different disk than the Trash), or macOS refused a move
    // the user's permissions allow (App Management). Finder can still move it, asking for a password
    // itself when one is needed. AppZap shows the steps, selects the app in Finder when asked, and
    // checks every half second whether the app reached the Trash.
    private func beginFinderHandoff(_ handoff: FinderHandoff, appName: String) {
        self.handoff = handoff
        historyRevision += 1
        finderWait = FinderWait(appName: appName, appURL: handoff.application.url,
                                remainingCount: handoff.remaining.count,
                                requiresAdministrator: UninstallScanner.requiresAdministrator(at: handoff.application.url),
                                reason: handoff.reason)
        handoffTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, let handoff = self.handoff else { return }
                switch handoff.status {
                case .waiting:
                    continue
                case .moved(let destination):
                    self.resumeAfterFinder(destination: destination)
                    return
                case .movedElsewhere:
                    self.endFinderHandoff(reason: UninstallError.movedOutsideTrash.localizedDescription)
                    return
                case .replaced:
                    self.endFinderHandoff(reason: UninstallError.changedItem.localizedDescription)
                    return
                }
            }
        }
    }

    func showApplicationInFinder() {
        guard let url = finderWait?.appURL else { return }
        reveal([url])
    }

    // Selects items in Finder, for the Finder handoff and for Zap History.
    func reveal(_ urls: [URL]) {
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func cancelFinderHandoff() {
        // Finder may have moved the app since the last check.
        if let handoff, case .moved(let destination) = handoff.status {
            resumeAfterFinder(destination: destination)
            return
        }
        endFinderHandoff(reason: nil)
    }

    private func endFinderHandoff(reason: String?) {
        guard let handoff else { return }
        handoffTask?.cancel()
        handoffTask = nil
        self.handoff = nil
        let appName = finderWait?.appName ?? handoff.application.url.deletingPathExtension().lastPathComponent
        finderWait = nil
        let status = handoff.status
        let finderMoved = if case .moved = status { true } else { false }
        let historyError = AppTrash.cancel(handoff, status: status, reason: reason)
        historyRevision += 1
        let movedEarlier = handoff.alreadyMoved.count
        let earlier = movedEarlier == 0 ? ""
            : " AppZap had already moved \(movedEarlier) of its files to the Trash."
        if finderMoved {
            failures = [:]
            notice = "Finder moved \(appName) to the Trash. AppZap left its \(movedEarlier == 0 ? "" : "other ")related files in place."
                + earlier
            if var remaining = review {
                remaining.items.removeAll { $0.id == handoff.application.id }
                review = remaining
                selection.remove(handoff.application.id)
            }
        } else {
            failures = [handoff.application.id: reason ?? handoff.reason]
            // The app may have gone to another folder, or another item may have taken its place.
            notice = if case .waiting = status {
                movedEarlier == 0 ? "\(appName) and its related files are still in place."
                    : "\(appName) is still in place, and so are its other related files." + earlier
            } else {
                (movedEarlier == 0 ? "AppZap left the related files of \(appName) in place."
                    : "AppZap left the other related files of \(appName) in place.") + earlier + " See the details below."
            }
        }
        if let historyError { notice = "AppZap could not update the history. \(historyError)" }
    }

    private func resumeAfterFinder(destination: URL?) {
        guard let handoff, let review else { return }
        handoffTask?.cancel()
        handoffTask = nil
        self.handoff = nil
        finderWait = nil
        isZapping = true
        // Read the setting now; the user may have changed it during the wait.
        let playSound = UserDefaults.standard.object(forKey: "playZapSound") as? Bool ?? true
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                return AppTrash.resume(handoff, destination: destination)
            }.value
            isZapping = false
            finish(result, review: review, playSound: playSound)
            // The user was working in Finder. Show the result even if macOS keeps Finder active.
            NSApp.activate()
            NSApp.windows.first { $0.identifier?.rawValue == "appzap" }?.orderFrontRegardless()
        }
    }

    private func finish(_ result: TrashResult, review: UninstallReview, playSound: Bool) {
        let appURL = review.app.url
        historyRevision += 1
        if !result.moved.isEmpty {
            zapPulse += 1
            if playSound { sound.play() }
        }

        if result.failures.isEmpty && result.skipped.isEmpty && result.historyError == nil {
            completed = Completion(appName: review.app.name, count: result.moved.count)
            self.review = nil
            selection = []
        } else {
            var remainingReview = review
            let movedIDs = Set(result.moved.map(\.id))
            remainingReview.items.removeAll { movedIDs.contains($0.id) }
            self.review = remainingReview.items.isEmpty ? nil : remainingReview
            selection.subtract(movedIDs)
            failures = Dictionary(uniqueKeysWithValues: result.failures.map { ($0.item.id, $0.reason) })
            if let historyError = result.historyError {
                let count = result.moved.count
                notice = count == 0
                    ? "AppZap could not write the history. No files were moved. \(historyError)"
                    : "AppZap moved \(count) \(count == 1 ? "item" : "items") before it stopped writing history. \(historyError)"
            } else if !result.skipped.isEmpty {
                notice = "AppZap did not move the app, so it left the related files in place. See the details below."
            } else if result.moved.isEmpty {
                notice = "The selected files could not be moved. See the details below."
            } else {
                let count = result.moved.count
                notice = "\(count) \(count == 1 ? "item moved" : "items moved") to the Trash. See the remaining errors below."
            }
        }

        if result.moved.contains(where: { $0.kind == .application }) {
            apps.removeAll { $0.url.path == appURL.path }
        }
    }

    func previewSound() { sound.play() }
}

@MainActor
private final class ZapSound {
    private var player: AVAudioPlayer?

    func play() {
        if player == nil, let url = Bundle.main.url(forResource: "Zap", withExtension: "wav") {
            player = try? AVAudioPlayer(contentsOf: url)
        }
        player?.currentTime = 0
        player?.play()
    }
}
