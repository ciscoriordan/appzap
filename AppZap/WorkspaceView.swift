import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceView: View {
    let workspace: Workspace

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openWindow) private var openWindow
    @AppStorage("playZapSound") private var playZapSound = true
    @AppStorage("sidebarVisible") private var sidebarVisible = false
    @State private var query = ""
    @State private var dropTargeted = false

    private var columnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding {
            sidebarVisible ? .all : .detailOnly
        } set: { visibility in
            sidebarVisible = visibility != .detailOnly
        }
    }

    private var workspaceBackground: Color {
        colorScheme == .dark ? Color(nsColor: .underPageBackgroundColor) : Color(white: 0.93)
    }

    private var visibleApps: [InstalledApp] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return workspace.apps }
        return workspace.apps.filter {
            $0.name.localizedStandardContains(term) ||
            $0.bundleIdentifier?.localizedStandardContains(term) == true
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 175, ideal: 205, max: 290)
        } detail: {
            workspacePane
                .frame(minWidth: 390)
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Choose App…", systemImage: "folder", action: workspace.openPicker)
                    .help("Choose App (⌘O)")
                    .disabled(workspace.isBusy)
                Button("History", systemImage: "clock.arrow.circlepath") {
                    openWindow(id: "history")
                }
                .help("Zap History (⌘Y)")
            }
        }
        .task(id: sidebarVisible) {
            if sidebarVisible { await workspace.refreshApps() }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted, perform: handleDrop)
        .frame(width: sidebarVisible ? 610 : 450, height: 300)
    }

    private var sidebar: some View {
        let selectedApp = Binding(
            get: { workspace.activeURL },
            set: { url in
                if let url, url.path != workspace.activeURL?.path { workspace.scan(url) }
            }
        )

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Applications")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Refresh Applications", systemImage: "arrow.clockwise") {
                    Task { await workspace.refreshApps() }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Refresh Installed Apps")
                .disabled(workspace.isLoadingApps)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)

            List(selection: selectedApp) {
                ForEach(visibleApps) { app in
                    Label {
                        Text(app.name)
                            .lineLimit(1)
                    } icon: {
                        FileIcon(url: app.url, size: 18)
                    }
                    .tag(app.id)
                    .help(app.url.path)
                }
            }
            .listStyle(.sidebar)
            .overlay {
                if workspace.isLoadingApps && workspace.apps.isEmpty {
                    ProgressView().controlSize(.small)
                } else {
                    sidebarEmptyState
                }
            }
        }
        .searchable(text: $query, placement: .sidebar, prompt: "Search Applications")
        .disabled(workspace.isBusy)
    }

    @ViewBuilder
    private var sidebarEmptyState: some View {
        emptyAppListMessage
    }

    @ViewBuilder
    private var emptyAppListMessage: some View {
        if visibleApps.isEmpty {
            Text(query.isEmpty ? "No applications found" : "No matching applications")
                .font(.callout)
                .foregroundStyle(.secondary)
                .allowsHitTesting(false)
        }
    }

    private var workspacePane: some View {
        VStack(spacing: 0) {
            if let notice = workspace.notice {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(notice)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                Divider()
            }

            if let review = workspace.review {
                reviewPane(review)
            } else {
                intake
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(workspaceBackground)
        .overlay {
            if dropTargeted && !workspace.isBusy {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.tint, style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                    .padding(8)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay { RayGunShot(trigger: workspace.zapPulse) }
    }

    @ViewBuilder
    private var intake: some View {
        if let url = workspace.scanningURL {
            VStack(spacing: 10) {
                ProgressView()
                Text("Scanning \(url.deletingPathExtension().lastPathComponent)…")
                    .foregroundStyle(.secondary)
                Button("Cancel", action: workspace.dismissReview)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let completion = workspace.completed {
            ContentUnavailableView {
                Label("Moved to Trash", systemImage: "checkmark.circle")
            } description: {
                Text("\(completion.count) \(completion.count == 1 ? "item" : "items") from \(completion.appName)")
                    .textSelection(.enabled)
            }
        } else {
            ContentUnavailableView {
                VStack(spacing: 13) {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(style: StrokeStyle(lineWidth: 3, dash: [15, 8]))
                        .overlay {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 38, weight: .black))
                        }
                        .frame(width: 88, height: 88)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(dropTargeted ? "Release to Scan" : "Drop App Here")
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                }
            }
            .accessibilityIdentifier("dropZone")
        }
    }

    private func reviewPane(_ review: UninstallReview) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                FileIcon(url: review.app.url, size: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text(review.app.name)
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    let details = [review.app.bundleIdentifier, review.app.version.map { "Version " + $0 }]
                        .compactMap { $0 }.joined(separator: ", ")
                    if !details.isEmpty {
                        Text(details)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                Spacer()
                let closeButton = Button("Close Review", systemImage: "xmark.circle.fill",
                                         action: workspace.dismissReview)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Close Review")
                // While AppZap waits for Finder, Escape belongs to the Cancel button in the Finder steps.
                if workspace.isBusy {
                    closeButton.disabled(true)
                } else {
                    closeButton.keyboardShortcut(.cancelAction)
                }
            }
            .padding(14)
            Divider()

            if let wait = workspace.finderWait {
                finderHandoffPane(wait)
            } else {
                fileReview(review)
            }
        }
    }

    private func finderHandoffPane(_ wait: Workspace.FinderWait) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Move \(wait.appName) to the Trash in Finder")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text(wait.requiresAdministrator
                     ? "AppZap could not move this app as an administrator. Click Show in Finder, choose File > Move to Trash, then enter an administrator name and password when macOS asks."
                     : "macOS did not let AppZap move this app. Click Show in Finder, then choose File > Move to Trash.")
                    .fixedSize(horizontal: false, vertical: true)
                if !wait.reason.isEmpty {
                    Text(wait.reason)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(wait.remainingCount == 0
                     ? "AppZap will record the result in Zap History."
                     : "AppZap will then move the \(wait.remainingCount) other selected \(wait.remainingCount == 1 ? "item" : "items").")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Show in Finder", action: workspace.showApplicationInFinder)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("showInFinder")
            }
            .font(.callout)
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()

            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Waiting for Finder…")
                    .foregroundStyle(.secondary)
                    .font(.callout)
                Spacer()
                Button("Cancel", action: workspace.cancelFinderHandoff)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("cancelFinderHandoff")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder
    private func fileReview(_ review: UninstallReview) -> some View {
        HStack {
            Text("Files to Review")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            let allSelected = workspace.selection.count == review.items.count
            Button(allSelected ? "Deselect All" : "Select All") {
                workspace.selection = allSelected ? [] : Set(review.items.map(\.id))
            }
            .controlSize(.small)
            .disabled(workspace.isBusy)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)

        List(review.items) { item in
            fileRow(item, requiresAdministrator: item.requiresAdministrator)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .disabled(workspace.isBusy)
        Divider()

        HStack(spacing: 10) {
            let items = workspace.selectedItems
            if workspace.isZapping { ProgressView().controlSize(.small) }
            VStack(alignment: .leading, spacing: 2) {
                Text(items.isEmpty ? "No files selected" :
                        "\(items.count) selected, \(ReviewItem.sizeLabel(for: items))")
                    .font(.callout)
                    .monospacedDigit()
                if items.contains(where: \.requiresAdministrator) {
                    Text("AppZap will ask for an administrator password.")
                        .font(.caption)
                }
            }
            .foregroundStyle(.secondary)
            Spacer()
            Button("Zap") { workspace.zap(playSound: playZapSound) }
                .buttonStyle(.borderedProminent)
                .disabled(items.isEmpty || workspace.isBusy)
                .accessibilityIdentifier("zapButton")
                .help("Move selected files to the Trash")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func fileRow(_ item: ReviewItem, requiresAdministrator: Bool) -> some View {
        let checked = Binding(
            get: { workspace.selection.contains(item.id) },
            set: { selected in
                if selected { workspace.selection.insert(item.id) }
                else { workspace.selection.remove(item.id) }
            }
        )

        return HStack(alignment: .top, spacing: 8) {
            Toggle(isOn: checked) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.url.lastPathComponent)
                        .lineLimit(1)
                    Text(item.pathLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let hint = item.match.reviewHint {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if item.kind == .receipt {
                        Text("macOS forgets this package, and a copy of the receipt goes to the Trash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if requiresAdministrator {
                        Text("Needs an administrator password")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let error = workspace.failures[item.id] {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .toggleStyle(.checkbox)
            .help(item.url.path)
            Spacer(minLength: 8)
            Text(item.kind.rawValue)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.url.path, forType: .string)
            }
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !workspace.isBusy, providers.count == 1, let provider = providers.first else { return false }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { value, _ in
            let url: URL?
            if let data = value as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else {
                url = value as? URL
            }
            if let url { Task { @MainActor in workspace.scan(url) } }
        }
        return true
    }
}

private struct FileIcon: View {
    let url: URL
    let size: CGFloat

    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
