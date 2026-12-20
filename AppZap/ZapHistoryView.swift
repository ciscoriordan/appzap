import AppKit
import SwiftUI

struct ZapHistoryView: View {
    let revision: Int
    let reveal: ([URL]) -> Void

    @State private var snapshot: ZapHistory.Snapshot?
    @State private var loadError: String?
    @State private var showRevealError = false
    @State private var query = ""
    @State private var selectedZap: UUID?
    @State private var selectedFile: String?

    var body: some View {
        VStack(spacing: 0) {
            if let loadError {
                ContentUnavailableView("History Unavailable", systemImage: "exclamationmark.triangle",
                                       description: Text(loadError))
            } else if let snapshot {
                if snapshot.unreadableCount > 0 {
                    let count = snapshot.unreadableCount
                    Label("\(count) history \(count == 1 ? "entry could" : "entries could") not be read.",
                          systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    Divider()
                }
                if snapshot.entries.isEmpty {
                    ContentUnavailableView("No Zaps Yet", systemImage: "clock.arrow.circlepath",
                                           description: Text("Files you move to the Trash with AppZap appear here."))
                } else {
                    history(snapshot.entries)
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Loading Zap History")
            }
        }
        .task(id: revision) {
            let result = await Task.detached(priority: .utility) { Result { try ZapHistory().load() } }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let loaded):
                snapshot = loaded
                loadError = nil
            case .failure(let error):
                loadError = error.localizedDescription
            }
        }
        .alert("Trash Item Unavailable", isPresented: $showRevealError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The item is no longer available at its recorded location.")
        }
    }

    private func history(_ entries: [ZapHistoryEntry]) -> some View {
        let matching = search(entries)
        let grouped = Dictionary(grouping: matching) { Calendar.current.startOfDay(for: $0.date) }
        let active = matching.first { $0.id == selectedZap }
        let rows = active?.items ?? []
        return NavigationSplitView {
            List(selection: $selectedZap) {
                ForEach(grouped.keys.sorted(by: >), id: \.self) { date in
                    Section(dateLabel(date)) {
                        ForEach(grouped[date, default: []]) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.appName)
                                    .lineLimit(1)
                                Text(entry.date, format: .dateTime.hour().minute())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .tag(entry.id)
                            .help(entry.bundleIdentifier ?? entry.appName)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 155, ideal: 200, max: 280)
        } detail: {
            if let active {
                fileList(active)
            } else if matching.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                ContentUnavailableView("Select a Zap", systemImage: "sidebar.left")
            }
        }
        .navigationSplitViewStyle(.balanced)
        .searchable(text: $query, placement: .toolbar, prompt: "Search History")
        .onChange(of: matching.map(\.id), initial: true) { _, ids in
            if selectedZap.map({ ids.contains($0) }) != true { selectedZap = ids.first }
        }
        .onChange(of: rows.map(\.id), initial: true) { _, ids in
            if selectedFile.map({ ids.contains($0) }) != true { selectedFile = ids.first }
        }
    }

    private func search(_ entries: [ZapHistoryEntry]) -> [ZapHistoryEntry] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return entries }
        return entries.compactMap { entry in
            if entry.appName.localizedStandardContains(term)
                || entry.bundleIdentifier?.localizedStandardContains(term) == true {
                return entry
            }
            var filtered = entry
            filtered.items = entry.items.filter {
                $0.originalPath.localizedStandardContains(term) ||
                $0.trashPath?.localizedStandardContains(term) == true ||
                $0.kind.rawValue.localizedStandardContains(term) ||
                $0.match.reviewHint?.localizedStandardContains(term) == true
            }
            return filtered.items.isEmpty ? nil : filtered
        }
    }

    private func dateLabel(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private func fileList(_ entry: ZapHistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.appName)
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(entry.date, format: .dateTime.year().month(.abbreviated).day().hour().minute())
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)

            Table(entry.items, selection: $selectedFile) {
                TableColumn("File") { item in
                    Text(item.filename)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.originalPath)
                }
                .width(min: 125, ideal: 215)
                TableColumn("Kind") { item in Text(item.kind.rawValue) }
                    .width(min: 72, ideal: 99)
                TableColumn("Result") { item in
                    Text(item.outcome.label)
                        .foregroundStyle(item.outcome.isUnresolved ? .red : .secondary)
                }
                .width(min: 112, ideal: 137)
            }
            .tableStyle(.inset(alternatesRowBackgrounds: false))

            if let file = entry.items.first(where: { $0.id == selectedFile }) {
                Divider()
                fileDetails(file)
            }
        }
    }

    private func fileDetails(_ file: ZapHistoryEntry.Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Original Path")
                .font(.caption.weight(.semibold))
            Text(file.originalPath)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
                .help(file.originalPath)

            if let hint = file.match.reviewHint {
                Text(hint).font(.caption).foregroundStyle(.secondary)
            }
            if let error = file.errorMessage {
                Text(error).font(.callout).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(file.originalPath, forType: .string)
                }
                if file.trashPath != nil {
                    Button("Show in Finder") { reveal(file) }
                }
            }
            .controlSize(.small)
        }
        .padding(12)
    }

    private func reveal(_ item: ZapHistoryEntry.Item) {
        if let path = item.trashPath, let stamp = item.trashStamp {
            let url = URL(filePath: path)
            if FileStamp(url) == stamp {
                reveal([url])
                return
            }
        }
        showRevealError = true
    }
}
