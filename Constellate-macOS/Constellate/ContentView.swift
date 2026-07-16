import SwiftUI
import UniformTypeIdentifiers
import CoreSpotlight
import ConstellateCore

struct ContentView: View {
    @Bindable var model: AppModel
    let controller: GraphSceneController
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    @State private var importing = false
    @State private var exportingSnapshot = false
    @State private var exportingVault = false
    // Export payloads are built once, in the menu action — a `document:` argument
    // is re-evaluated on every body pass, which would zip the whole vault per UI
    // tick and can race the async link rebuild.
    @State private var snapshotDoc: DataDocument?
    @State private var vaultDoc: DataDocument?
    @State private var confirmErase = false
    @State private var dropTargeted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationSplitView {
            SidebarView(model: model)
                .navigationSplitViewColumnWidth(min: 210, ideal: 248, max: 320)
        } detail: {
            stage
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if !model.conversations.isEmpty {
                        TimelineView(model: model)
                    }
                }
        }
        .inspector(isPresented: $model.inspectorPresented) {
            InspectorView(model: model, controller: controller)
                .inspectorColumnWidth(min: 320, ideal: 460, max: 620)
        }
        .toolbar { toolbarContent }
        .searchable(text: $searchText, placement: .toolbar,
                    prompt: "Search all messages — \"phrases\", AND/OR/NOT, prefix*, concepts")
        .searchFocusedCompat($searchFocused)
        .onChange(of: searchText) {
            model.runSearch(searchText)
        }
        .onSubmit(of: .search) {
            if let first = model.searchResults.first {
                model.select(first.index)
                controller.focus(on: first.index, zoom: true)
            }
        }
        .onAppear {
            model.setSearchField = { searchText = $0 }
        }
        .sheet(isPresented: $model.packPresented) {
            ContextPackSheet(model: model)
        }
        .sheet(isPresented: $model.profilePresented) {
            ProfileSheet(model: model, controller: controller)
        }
        // Spotlight deep link: ⌘Space result → this conversation
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            if let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String {
                model.selectById(id)
                if model.selected >= 0 { controller.focus(on: model.selected, zoom: true) }
            }
        }
        .navigationSubtitle(subtitle)
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [.zip, .json, UTType(filenameExtension: "jsonl") ?? .json, UTType(filenameExtension: "md") ?? .plainText, .plainText, .folder],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                Task { await model.importFiles(urls: urls) }
            }
        }
        .fileExporter(isPresented: $exportingSnapshot,
                      document: snapshotDoc,
                      contentType: .json,
                      defaultFilename: "constellate-snapshot") { result in
            snapshotDoc = nil
            if case .success(let url) = result { model.statusMessage = "Snapshot saved to \(url.lastPathComponent)." }
        }
        .fileExporter(isPresented: $exportingVault,
                      document: vaultDoc,
                      contentType: .zip,
                      defaultFilename: "constellate-obsidian-vault") { result in
            vaultDoc = nil
            if case .success = result { model.statusMessage = "Vault exported — unzip into an Obsidian vault." }
        }
        .confirmationDialog("Erase all imported conversations from this Mac?",
                            isPresented: $confirmErase) {
            Button("Erase all local data", role: .destructive) {
                Task { await model.eraseAllData() }
            }
        } message: {
            Text("Your original export files are unaffected.")
        }
    }

    private var subtitle: String {
        guard !model.conversations.isEmpty else { return "" }
        if let set = model.searchSet {
            return "\(set.count) match\(set.count == 1 ? "" : "es")"
        }
        return "\(model.visibleCount) / \(model.conversations.count) chats · \(model.edges.count) links"
    }

    private func vaultData() -> Data {
        guard let link = model.link else { return Data() }
        return obsidianVaultZip(convs: model.conversations, link: link, clusters: model.clusters)
    }

    // MARK: stage

    private var stage: some View {
        ZStack {
            backgroundGradient
            GraphView(model: model, controller: controller)
            if model.conversations.isEmpty {
                EmptyStateView(model: model, importing: $importing)
                    .transition(reduceMotion ? .identity : .opacity)
            }
            overlays
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: model.conversations.isEmpty)
        // drag-and-drop import: same types as the Import button; Finder drags
        // arrive as file URLs with sandbox access granted by the drop itself
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty else { return false }
            Task { await model.importFiles(urls: urls, origin: "drag and drop") }
            return true
        } isTargeted: { dropTargeted = $0 }
    }

    private var backgroundGradient: some View {
        // matches the web stage: subtle radial glow over near-black
        RadialGradient(colors: [Color(nsColor: NSColor(hexRGB: 0x131318)), Color(nsColor: NSColor(hexRGB: 0x0a0a0c))],
                       center: UnitPoint(x: 0.62, y: 0.34),
                       startRadius: 60, endRadius: 900)
            .ignoresSafeArea()
    }

    @ViewBuilder
    private var overlays: some View {
        // "/" focuses search from anywhere (invisible, zero-size)
        Button("") { searchFocused = true }
            .keyboardShortcut("/", modifiers: [])
            .buttonStyle(.plain)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        // search results panel
        if !model.filters.search.trimmingCharacters(in: .whitespaces).isEmpty {
            SearchPanelView(model: model, controller: controller)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(14)
        }
        // cmd-click multi-selection chip
        if !model.multiSelection.isEmpty {
            HStack(spacing: 10) {
                Text("\(model.multiSelection.count) selected")
                    .font(.callout.weight(.medium))
                Button("Context pack…") {
                    model.presentPack(members: model.multiSelection.sorted(),
                                      label: "\(model.multiSelection.count) selected conversations")
                }
                .controlSize(.small)
                Button("Hide") {
                    Task { await model.hideConversations(model.multiSelection.sorted()) }
                }
                .controlSize(.small)
                .help("Hide these conversations everywhere (restorable from the Export menu)")
                Button("Clear") { model.clearMultiSelect() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .padding(16)
        }
        // hover card
        if let c = model.conversation(model.hovered) {
            VStack(alignment: .leading, spacing: 2) {
                Text(c.title).font(.callout)
                Text("\(c.provider)\(c.model.isEmpty ? "" : " · \(c.model)") · \(c.msgCount) msgs · \(fmtDate(c.created))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            .frame(maxWidth: 340)
            .allowsHitTesting(false)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 16)
        }
        // axes legend
        if model.layoutMode == .axes, let axes = model.axesLayout {
            AxisLegendView(axes: axes, info: model.axesInfo)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .padding(14)
                .allowsHitTesting(false)
        }
        // status toast
        if let status = model.statusMessage, model.isWorking {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(status).font(.callout)
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 24)
            .allowsHitTesting(false)
        }
        // error toast — independent of isWorking (a failed import must never
        // be invisible), dismissable, stays until the next import attempt
        if let error = model.errorMessage {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(error)
                    .font(.callout)
                    .lineLimit(6)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Button {
                    model.errorMessage = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.orange.opacity(0.55)))
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, model.isWorking ? 72 : 24)
        }
        // drag-and-drop target highlight
        if dropTargeted {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [9, 6]))
                .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
                .overlay {
                    VStack(spacing: 8) {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 34, weight: .medium))
                        Text("Drop exports to import")
                            .font(.title3.weight(.semibold))
                        Text("ChatGPT .zip · Claude .zip · Gemini Takeout .json · Markdown · snapshots")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(18)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                .padding(10)
                .allowsHitTesting(false)
        }
    }

    // MARK: toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup {
            Picker("Layout", selection: $model.layoutMode) {
                ForEach(LayoutMode.allCases) { mode in
                    Label(mode.label, systemImage: mode.symbol).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .help("Galaxy: proximity means similarity. Axes: X time, Y and Z topic contrasts.")

            Button {
                importing = true
            } label: {
                Label("Import", systemImage: "square.and.arrow.down")
            }
            .help("Import provider exports: ChatGPT .zip, Claude .zip, Gemini Takeout .json, markdown, snapshots")

            Menu {
                Button("Obsidian vault (.zip of markdown)") {
                    vaultDoc = DataDocument(data: vaultData(), type: .zip)
                    exportingVault = true
                }
                Button("Snapshot (.json — re-importable)") {
                    snapshotDoc = DataDocument(data: (try? snapshotJSON(model.conversations)) ?? Data(), type: .json)
                    exportingSnapshot = true
                }
                Divider()
                Button("Context pack from search results…") {
                    model.presentPack(members: model.searchResults.map(\.index),
                                      label: model.filters.search)
                }
                .disabled(model.searchResults.isEmpty)
                Button("Context pack from selection…") {
                    model.presentPack(members: model.multiSelection.sorted(),
                                      label: "\(model.multiSelection.count) selected conversations")
                }
                .disabled(model.multiSelection.isEmpty)
                if model.filters.cluster >= 0, model.filters.cluster < model.clusters.count {
                    Button("Context pack from topic “\(model.clusterDisplayName(model.filters.cluster))”…") {
                        let cl = model.clusters[model.filters.cluster]
                        model.presentPack(members: cl.members, label: model.clusterDisplayName(model.filters.cluster))
                    }
                }
                Divider()
                Button("About me profile…") { model.profilePresented = true }
                    .disabled(model.conversations.isEmpty)
                if model.hiddenTombstones > 0 {
                    Button("Restore \(model.hiddenTombstones) hidden conversation\(model.hiddenTombstones == 1 ? "" : "s")") {
                        Task { await model.restoreHidden() }
                    }
                }
                Divider()
                Button("Load demo universe") {
                    Task { await model.loadDemoUniverse() }
                }
                Divider()
                Button("Erase all local data…", role: .destructive) { confirmErase = true }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
        }
    }
}

/// First-run panel matching the web app's empty state.
struct EmptyStateView: View {
    @Bindable var model: AppModel
    @Binding var importing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Your entire LLM history, as one universe.")
                .font(.system(.title, design: .serif).weight(.bold))
            Text("Every conversation becomes a star in a 3D universe. Related chats pull together into constellations, linked by meaning, computed entirely on this Mac. Or switch to Axes and read position directly: time across, topics up and out. Nothing you import ever leaves your computer.")
                .foregroundStyle(.secondary)
            VStack(spacing: 4) {
                Text("Import provider export files")
                Text("ChatGPT .zip · Claude .zip · Gemini Takeout .json · Markdown · snapshots")
                    .fontWeight(.semibold)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(20)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                    .foregroundStyle(.tertiary)
            )
            HStack(spacing: 8) {
                Button("Import files…") { importing = true }
                    .buttonStyle(.borderedProminent)
                Button("Load demo universe") {
                    Task { await model.loadDemoUniverse() }
                }
            }
            Text("Local-first: parsing, linking and rendering all happen in this app. No network, no telemetry. Data persists on this Mac until you erase it.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(36)
        .frame(maxWidth: 600)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.4), radius: 35, y: 12)
        .padding(40)
    }
}

/// Bottom-left legend explaining all three axes, pole terms included.
struct AxisLegendView: View {
    let axes: AxesLayout
    let info: [AxisInfo]?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            row("X", .orange, describe(0, fallback: "time — when the conversation happened"))
            row("Y", .green, describe(1, fallback: "topic axis 1 — \(join(axes.ax1.neg)) ↔ \(join(axes.ax1.pos))"))
            row("Z", Color(nsColor: NSColor(hexRGB: 0x64d2ff)), describe(2, fallback: "topic axis 2 — \(join(axes.ax2.neg)) ↔ \(join(axes.ax2.pos))"))
        }
        .font(.caption)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
        .frame(maxWidth: 360, alignment: .leading)
    }

    /// One line per axis describing whatever it is mapped to; topic axes keep
    /// their pole terms, provider lanes list the lane order.
    private func describe(_ i: Int, fallback: String) -> String {
        guard let info, info.count == 3 else { return fallback }
        let a = info[i]
        switch a.field {
        case .time: return "time — when the conversation happened"
        case .topic1, .topic2:
            return "\(a.field.label.lowercased()) — \(a.negLabel) ↔ \(a.posLabel)"
        case .words, .messages:
            return "\(a.field.label.lowercased()) — \(a.negLabel) ↔ \(a.posLabel)"
        case .provider:
            return "provider lanes — \(a.ticks.map(\.label).joined(separator: " · "))"
        }
    }

    private func join(_ terms: [String]) -> String {
        terms.prefix(2).joined(separator: "·")
    }

    private func row(_ axis: String, _ color: Color, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(axis).bold().foregroundStyle(color).frame(width: 14, alignment: .leading)
            Text(text).foregroundStyle(.secondary)
        }
    }
}

private extension View {
    /// `.searchFocused` shipped in macOS 15; on 14 the "/" shortcut simply
    /// doesn't move focus (the search field itself still works normally).
    @ViewBuilder
    func searchFocusedCompat(_ binding: FocusState<Bool>.Binding) -> some View {
        if #available(macOS 15.0, *) {
            searchFocused(binding)
        } else {
            self
        }
    }
}

/// Generic FileDocument wrapper for fileExporter.
struct DataDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json, .zip, .data] }
    var data: Data
    var type: UTType

    init(data: Data, type: UTType) {
        self.data = data
        self.type = type
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
        type = .data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
