import Foundation
import Observation
import AppKit
import ConstellateCore

enum LayoutMode: String, CaseIterable, Identifiable {
    case galaxy, axes
    var id: String { rawValue }
    var label: String { self == .galaxy ? "Galaxy" : "Axes" }
    var symbol: String { self == .galaxy ? "sparkles" : "chart.xyaxis.line" }
}

enum ColorMode: String, CaseIterable, Identifiable, Codable {
    case provider, cluster, age, words
    var id: String { rawValue }
    var label: String {
        switch self {
        case .provider: return "Provider"
        case .cluster: return "Topic cluster"
        case .age: return "Age"
        case .words: return "Word count"
        }
    }
    /// Continuous modes render as the editable two-anchor OKLab ramp.
    var isContinuous: Bool { self == .age || self == .words }
}

enum LinkEngine: String, CaseIterable, Identifiable, Codable {
    case lexical, semantic, blended
    var id: String { rawValue }
    var label: String {
        switch self {
        case .lexical: return "Lexical"
        case .semantic: return "Semantic"
        case .blended: return "Blended"
        }
    }
}

/// Provider brand colors, identical to the web app's PROV_COLORS.
let providerColors: [String: NSColor] = [
    "chatgpt": NSColor(hexRGB: 0x74aa9c), "claude": NSColor(hexRGB: 0xd97757),
    "gemini": NSColor(hexRGB: 0x6c9eeb), "grok": NSColor(hexRGB: 0xaab2bd),
    "perplexity": NSColor(hexRGB: 0x20808d), "deepseek": NSColor(hexRGB: 0x5b8def),
    "mistral": NSColor(hexRGB: 0xf0912d), "copilot": NSColor(hexRGB: 0x9db4c0),
    "local": NSColor(hexRGB: 0x8fbc72), "ollama": NSColor(hexRGB: 0x8fbc72),
    "markdown": NSColor(hexRGB: 0xc9b458), "other": NSColor(hexRGB: 0x9a938c)
]
let clusterPalette: [NSColor] = [0xd97757, 0x74aa9c, 0x6c9eeb, 0xc9b458, 0x8fbc72, 0xb07aa1,
                                 0xe0a458, 0x20808d, 0xaab2bd, 0xcf6a87, 0x7aa6c2, 0xa3907c,
                                 0x88a04b, 0xc96f5b].map(NSColor.init(hexRGB:))

func providerColor(_ p: String) -> NSColor {
    providerColors[p] ?? providerColors["other"]!
}

/// Stable palette slot for a cluster: keyed by its label hash rather than its
/// size rank, so colors don't reshuffle every time a relink reorders clusters.
func clusterColorIndex(_ label: String) -> Int {
    var h: UInt32 = 5381
    for u in label.utf16 { h = h &* 33 &+ UInt32(u) }
    return Int(h % UInt32(clusterPalette.count))
}

extension NSColor {
    convenience init(hexRGB v: Int) {
        self.init(srgbRed: CGFloat((v >> 16) & 255) / 255,
                  green: CGFloat((v >> 8) & 255) / 255,
                  blue: CGFloat(v & 255) / 255, alpha: 1)
    }
}

struct Filters {
    var providers: Set<String> = []           // empty = all
    var timeMin: Double = 0
    var timeMax: Double = .infinity
    var cluster: Int = -1
    var search: String = ""
}

struct ImportSummary: Identifiable {
    let id = UUID()
    let message: String
}

@Observable
@MainActor
final class AppModel {
    var conversations: [Conversation] = []
    var link: LinkResult?
    var edges: [Edge] = []
    var clusters: [Cluster] = []
    var byConv: [Int] = []
    var axesLayout: AxesLayout?
    var topTerms: [String] = []
    var searchBlobs: [String] = []

    var layoutMode: LayoutMode = .galaxy
    var colorMode: ColorMode = .provider
    var showLabels = true
    var linkThreshold: Double = 0.18
    var maxLinksPerChat: Double = 4
    /// Chosen by head-to-head evaluation on the real corpus (see README):
    /// blended = mean of anisotropy-corrected embedding cosine and TF-IDF.
    var linkEngine: LinkEngine = .blended
    /// Primary link control: disparity-filter significance. Lower = stricter.
    var useSignificance = true
    var significance: Double = 0.35

    // view settings, persisted in the kv store (see persistViewSettings)
    var edgeLuminance: Double = 1.6      // > 1 so edges read clearly by default
    var edgeWidth: Double = 1.5          // px
    var nodeLuminance: Double = 1.0
    var nodeSizeScale: Double = 1.0
    var glowIntensity: Double = 0.9      // bloom; 0 disables
    var showLinks = true
    var invertOrbitX = false             // drag-direction preference, see orbitBy
    var invertOrbitY = false
    var axesMapping: AxesMapping = .standard
    var providerColorOverrides: [String: String] = [:]      // provider → #rrggbb
    var gradientLowHex = "#5c66a6"       // continuous-ramp anchors ≈ the web age
    var gradientHighHex = "#cca67c"      // ramp's endpoints, user-editable

    // semantic engine state
    let embedder = SemanticEmbedder()
    var embeddingsReady = false
    private var embVectors: [[Float]?] = []
    private var qVectors: [[Float]?] = []
    /// Active engine's candidate lists (falls back to TF-IDF cands).
    private var engineCands: [[(j: Int, s: Double)]] = []

    // duplicates + hidden tombstones
    var duplicateGroups: [DuplicateGroup] = []
    var hiddenTombstones = 0

    /// Per-provider: when the most recent export containing that provider was
    /// imported (kv-persisted). Newest-conversation dates come straight from
    /// the archive; this records when the user last FED it.
    var providerImportDates: [String: Double] = [:]

    // on-device intelligence (graceful everywhere it's unavailable)
    let assistant = ArchiveAssistant()
    var askAnswer: String? = nil
    var askCitations: [Int] = []       // conversation indices behind [n]
    var isAsking = false
    /// member-hash → model-generated topic name (also cached in kv "ai:c:").
    var clusterNames: [String: String] = [:]
    /// "a-b" cluster pair → one-sentence gap explanation.
    var gapExplanations: [String: String] = [:]

    // persistent profile (About me)
    var profile = Profile()
    var profilePresented = false
    static let profileBudgets = [1_200, 2_500, 6_000]

    // topic lifecycles
    var lifecycles: [TopicLifecycle] = []
    private var lifecycleSavedFilters: (Double, Double)? = nil
    var lifecycleFocusCluster: Int? = nil

    // time-lapse playback
    var timelapseActive = false
    var timelapseSpeed = 1.0
    private var timelapseTask: Task<Void, Never>? = nil
    private var timelapseSavedFilters: (Double, Double)? = nil

    // insights
    var insightGaps: [StructuralGap] = []
    var recurrence: [RecurrenceGroup] = []
    /// Recurrence near-duplicate cutoff (raw cosine), tuned on the real
    /// corpus: 0.90 chains distinct questions of one project, 0.97 splits
    /// paraphrases; 0.94 groups paraphrases without chaining.
    static let recurrenceCutoff = 0.94
    /// Selected insight: highlights communities and draws the bridge.
    var insightFocus: InsightFocus? = nil
    struct InsightFocus: Equatable {
        var communities: [Int]        // cluster indices to highlight
        var bridge: (Int, Int)?       // conversation pair for the dashed line
        var members: [Int]            // all highlighted conversations
        static func == (l: InsightFocus, r: InsightFocus) -> Bool {
            l.communities == r.communities && l.members == r.members
                && l.bridge?.0 == r.bridge?.0 && l.bridge?.1 == r.bridge?.1
        }
    }

    /// End labels / ticks for the mapped axes, alongside axesLayout.
    var axesInfo: [AxisInfo]? = nil      // [x, y, z]
    /// Conversations whose timestamps fell outside the robust time fence —
    /// clamped on the time axis (never allowed to stretch it) and surfaced
    /// in the sidebar instead of silently hidden.
    var timeOutliers: Set<Int> = []
    /// Cached PCA so axis remapping doesn't re-tokenize.
    private var pcaCache: PCAResult? = nil
    var wordLogMin: Double = 0
    var wordLogSpan: Double = 1

    /// Live pedagogy for the link sliders: what the current threshold/K
    /// actually produce on the loaded corpus, and the weakest link on screen
    /// with the terms that connect it — so "when does a link become a
    /// coincidence" is visible instead of guessed.
    struct LinkStats {
        var linkCount = 0
        var unlinkedPercent = 0
        var clusterCount = 0
        var weakest: (a: String, b: String, w: Double, shared: [String])? = nil
        var avgNthSim: Double? = nil
    }
    var linkStats = LinkStats()

    var filters = Filters()
    var selected: Int = -1
    var hovered: Int = -1
    var searchSet: Set<Int>? = nil
    /// Blended search results (FTS5 + semantic), best first.
    var searchResults: [SearchRanked] = []
    var searchLatencyMS: Double? = nil
    /// conversation id → index for mapping FTS hits back to the graph.
    private var idIndex: [String: Int] = [:]

    // context packs
    var packMembers: [Int] = []
    var packLabel = ""
    var packPresented = false
    /// Cmd-click multi-select in the graph, one source of pack members.
    var multiSelection: Set<Int> = []

    var isWorking = false
    var statusMessage: String? = nil
    /// Import/storage failures — rendered as a dismissable error toast that
    /// does NOT depend on isWorking (the status toast does, which is exactly
    /// how a failed 382 MB import once showed nothing at all).
    var errorMessage: String? = nil
    var lastImportSummary: ImportSummary? = nil
    var inspectorPresented = false

    var ageMin: Double = 0
    var ageSpan: Double = 1

    /// Bumped whenever node geometry must be rebuilt (import, relink).
    var universeGeneration = 0
    /// Bumped when only colors/visibility need re-sync.
    var drawGeneration = 0

    let store: ConversationStore?
    let folderWatcher = FolderWatcher()
    private var relinkTask: Task<Void, Never>? = nil

    nonisolated static func defaultStorePath() -> String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("Constellate/constellate.db").path
    }

    init(storePath: String = AppModel.defaultStorePath()) {
        store = try? ConversationStore(path: storePath)
        loadViewSettings()
        if let data = store?.kvGet("profile"),
           let p = try? JSONDecoder().decode(Profile.self, from: data) {
            profile = p
        }
        if let data = store?.kvGet("providerImports"),
           let d = try? JSONDecoder().decode([String: Double].self, from: data) {
            providerImportDates = d
        }
        folderWatcher.onFilesChanged = { [weak self] files in
            Task { @MainActor in
                await self?.importFiles(urls: files, origin: "folder sync")
            }
        }
        folderWatcher.attach(store: store)
    }

    // MARK: - view settings persistence (kv store)

    private struct ViewSettings: Codable {
        var colorMode: ColorMode
        var showLabels: Bool
        var linkThreshold: Double
        var maxLinksPerChat: Double
        var edgeLuminance: Double
        var edgeWidth: Double
        var nodeLuminance: Double
        var nodeSizeScale: Double
        var glowIntensity: Double?
        var showLinks: Bool?
        var invertOrbitX: Bool?
        var invertOrbitY: Bool?
        var linkEngine: LinkEngine?
        var useSignificance: Bool?
        var significance: Double?
        var axesMapping: AxesMapping
        var providerColorOverrides: [String: String]
        var gradientLowHex: String
        var gradientHighHex: String
    }
    private static let viewSettingsKey = "viewSettings"

    func persistViewSettings() {
        let s = ViewSettings(colorMode: colorMode, showLabels: showLabels,
                             linkThreshold: linkThreshold, maxLinksPerChat: maxLinksPerChat,
                             edgeLuminance: edgeLuminance, edgeWidth: edgeWidth,
                             nodeLuminance: nodeLuminance, nodeSizeScale: nodeSizeScale, glowIntensity: glowIntensity, showLinks: showLinks,
                             invertOrbitX: invertOrbitX, invertOrbitY: invertOrbitY,
                             linkEngine: linkEngine, useSignificance: useSignificance, significance: significance,
                             axesMapping: axesMapping, providerColorOverrides: providerColorOverrides,
                             gradientLowHex: gradientLowHex, gradientHighHex: gradientHighHex)
        if let data = try? JSONEncoder().encode(s) {
            store?.kvSet(Self.viewSettingsKey, data)
        }
    }

    private func loadViewSettings() {
        guard let data = store?.kvGet(Self.viewSettingsKey),
              let s = try? JSONDecoder().decode(ViewSettings.self, from: data) else { return }
        colorMode = s.colorMode
        showLabels = s.showLabels
        linkThreshold = s.linkThreshold
        maxLinksPerChat = s.maxLinksPerChat
        edgeLuminance = s.edgeLuminance
        edgeWidth = s.edgeWidth
        nodeLuminance = s.nodeLuminance
        nodeSizeScale = s.nodeSizeScale
        glowIntensity = s.glowIntensity ?? 0.9
        showLinks = s.showLinks ?? true
        invertOrbitX = s.invertOrbitX ?? false
        invertOrbitY = s.invertOrbitY ?? false
        linkEngine = s.linkEngine ?? .blended
        useSignificance = s.useSignificance ?? true
        significance = s.significance ?? 0.35
        axesMapping = s.axesMapping
        providerColorOverrides = s.providerColorOverrides
        gradientLowHex = s.gradientLowHex
        gradientHighHex = s.gradientHighHex
    }

    /// Engine changed: rebuild candidates (and embeddings if needed).
    func engineChanged() {
        persistViewSettings()
        Task { await rebuildAll() }
    }

    func effectiveProviderColor(_ p: String) -> NSColor {
        if let hex = providerColorOverrides[p], let c = NSColor(hexRGBString: hex) { return c }
        return providerColor(p)
    }

    /// X/Y/Z field changed: re-derive targets/labels from the cached PCA and
    /// rebuild the universe (galaxy seeding depends on axes targets, like the web).
    func remapAxes() {
        persistViewSettings()
        guard let pca = pcaCache, !conversations.isEmpty else { return }
        let fence = robustTimeOutliers(conversations.map(\.created))
        var layoutConvs = conversations
        for i in fence.outliers {
            layoutConvs[i].created = max(fence.lo, min(fence.hi, layoutConvs[i].created))
        }
        timeOutliers = fence.outliers
        guard let mapped = computeAxesLayoutMapped(convs: layoutConvs, pca: pca, mapping: axesMapping) else { return }
        axesLayout = mapped.layout
        axesInfo = [mapped.x, mapped.y, mapped.z]
        universeGeneration += 1
    }

    var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    // MARK: - boot

    func boot() async {
        if let store {
            do {
                let cached = try store.loadAll()
                if !cached.isEmpty {
                    conversations = cached.sorted { $0.created < $1.created }
                    purgeJunkImports()
                    statusMessage = "Restored \(conversations.count) conversations from local cache."
                    await rebuildAll()
                    SpotlightIndexer.reindexIfNeeded(convs: conversations, store: store)
                }
            } catch {
                RenderLog.error("boot: local store could not be read: \(error)")
                errorMessage = "The local store could not be read: \(error.localizedDescription)"
            }
        }
        folderWatcher.resume()
        // `Constellate --import <path>` imports through the normal pipeline on launch
        let args = CommandLine.arguments
        if let flag = args.firstIndex(of: "--import"), flag + 1 < args.count {
            await importFiles(urls: [URL(fileURLWithPath: args[flag + 1])], origin: "launch argument")
        }
        if args.contains("--ui-probe") { startUIProbe() }
    }

    /// `--ui-probe`: steps each view setting to an extreme and back on a timer,
    /// through exactly the property writes the sidebar sliders make, so the
    /// render pipeline can be verified visually without touching the mouse.
    /// Sidebar scroll hook (set by SidebarView) so insight selections and the
    /// probe can bring the Insights panel into view.
    var scrollSidebar: ((String) -> Void)? = nil
    /// Zoom hook for probe sweeps (wired by GraphView → controller.zoomBy).
    var probeZoom: ((Float) -> Void)? = nil
    /// Sets the toolbar search field text (wired by ContentView — the field is
    /// SwiftUI state, so Escape-to-clear and the sidebar term chips need this
    /// hook to reach it; the field's onChange then runs the search).
    var setSearchField: ((String) -> Void)? = nil

    /// Main-thread frame-cadence monitor for probe measurements: a 60 Hz timer
    /// whose actual intervals reveal how often the main thread (and the
    /// commits it issues) miss frame deadlines.
    @MainActor final class JitterMonitor {
        private var timer: Timer?
        private var last: CFTimeInterval = 0
        private var deltas: [Double] = []
        func start() {
            deltas = []
            last = CACurrentMediaTime()
            let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let now = CACurrentMediaTime()
                    self.deltas.append((now - self.last) * 1000)
                    self.last = now
                }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
        func stopAndReport(_ tag: String) {
            timer?.invalidate()
            timer = nil
            guard deltas.count > 10 else { return }
            let sorted = deltas.sorted()
            let p50 = sorted[sorted.count / 2]
            let p95 = sorted[Int(Double(sorted.count) * 0.95)]
            let worst = sorted.last ?? 0
            let over33 = deltas.filter { $0 > 33 }.count
            RenderLog.probe(String(format: "%@: frames=%d p50=%.1fms p95=%.1fms worst=%.0fms missed(>33ms)=%d",
                                   tag, deltas.count, p50, p95, worst, over33))
        }
    }
    let jitter = JitterMonitor()

    /// Hook for probe stages that need the scene controller (orbit tests);
    /// wired up by GraphView so the probe drives the same orbitBy a drag does.
    var probeOrbit: ((Float, Float) -> Void)? = nil

    private func startUIProbe() {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            // wait for the engine (embedding pass may be running on first boot)
            while self.isWorking { try? await Task.sleep(for: .seconds(2)) }
            try? await Task.sleep(for: .seconds(3))
            // zoom-out sweep in axes layout, labels on vs off — the decisive
            // A/B for the compositor stall; jitter stats print per stage
            let zoomSweep: @MainActor () async -> Void = {
                for _ in 0..<90 {
                    self.probeZoom?(40)
                    try? await Task.sleep(for: .milliseconds(66))
                }
            }
            let stages: [(name: String, run: @MainActor () async -> Void)] = [
                ("axes normal zoom", {
                    self.layoutMode = .axes
                    self.showLabels = true
                    self.drawGeneration += 1
                    try? await Task.sleep(for: .seconds(3))
                }),
                ("zoomout labels=on", {
                    self.jitter.start()
                    await zoomSweep()
                    self.jitter.stopAndReport("zoomout labels=on")
                }),
                ("zoomed-out hold", {
                    try? await Task.sleep(for: .seconds(3))
                }),
                ("reset zoom", {
                    self.probeZoom?(-3600)
                    try? await Task.sleep(for: .seconds(2))
                }),
                ("zoomout labels=off", {
                    self.showLabels = false
                    self.drawGeneration += 1
                    try? await Task.sleep(for: .seconds(1))
                    self.jitter.start()
                    await zoomSweep()
                    self.jitter.stopAndReport("zoomout labels=off")
                    self.showLabels = true
                    self.probeZoom?(-3600)
                    self.drawGeneration += 1
                }),
            ]
            for stage in stages {
                RenderLog.probe("stage START \(stage.name)")
                await stage.run()
                try? await Task.sleep(for: .seconds(1))
                RenderLog.probe("stage END \(stage.name)")
            }
                        RenderLog.probe("probe complete")
        }
    }

    /// Remove "conversations" the folder watcher ingested from the app's own
    /// docs before FolderWatcher.isIgnoredFileName existed (README, prompt
    /// file, research notes, notebooklm setup). Titles come from the markdown
    /// parser's filename rule (extension stripped, -/_ runs → spaces); only
    /// markdown-provider rows are candidates, so real exports are untouched.
    private func purgeJunkImports() {
        let junkTitles: Set<String> = ["readme", "claude code prompt", "notebooklm claude setup"]
        var junk = conversations.filter { c in
            guard c.id.hasPrefix("markdown:") else { return false }
            let t = c.title.lowercased()
            return junkTitles.contains(t) || t.hasSuffix("research")
        }
        // the timestamp invariant, applied retroactively: repair dateless
        // conversations from their message timestamps; the unrepairable are
        // not real chats (a created == 0 node renders at 1970 and compresses
        // the whole time axis into its last two percent)
        var repaired = 0
        for i in conversations.indices where conversations[i].created < minimumPlausibleTimestamp {
            let c = conversations[i]
            if junk.contains(where: { $0.id == c.id }) { continue }
            if let t = c.messages.map(\.ts).filter({ $0 >= minimumPlausibleTimestamp }).min() {
                conversations[i].created = t
                if conversations[i].updated < minimumPlausibleTimestamp { conversations[i].updated = t }
                repaired += 1
            } else {
                junk.append(c)
                RenderLog.error("purge: dateless conversation removed — “\(c.title.prefix(60))” (\(c.provider))")
            }
        }
        if repaired > 0 { try? store?.upsert(conversations) }
        guard !junk.isEmpty || repaired > 0 else { return }
        let junkIds = Set(junk.map(\.id))
        conversations.removeAll { junkIds.contains($0.id) }
        try? store?.delete(ids: Array(junkIds))
        if !junk.isEmpty || repaired > 0 {
            statusMessage = "Removed \(junk.count) junk import\(junk.count == 1 ? "" : "s")\(repaired > 0 ? ", repaired \(repaired) dateless" : "")."
        }
    }

    // MARK: - import pipeline

    func importFiles(urls: [URL], origin: String = "import") async {
        guard !urls.isEmpty else { return }
        isWorking = true
        errorMessage = nil
        statusMessage = "Reading files…"
        var incoming: [Conversation] = []
        var kinds = Set<String>()
        var allErrors: [String] = []
        for url in urls {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            // core walker: memory-mapped reads, per-entry progress, and a
            // specific error string for every failure — never a silent []
            let batch = await Task.detached(priority: .userInitiated) { () -> ImportBatch in
                importURL(url) { message in
                    Task { @MainActor [weak self] in
                        if self?.isWorking == true { self?.statusMessage = message }
                    }
                }
            }.value
            for e in batch.errors { RenderLog.error("import \(origin): \(e)") }
            allErrors.append(contentsOf: batch.errors)
            for (_, result) in batch.results {
                incoming.append(contentsOf: result.convs)
                kinds.insert(result.kind)
            }
            // folder-sync bookkeeping: only files that actually yielded
            // conversations get marked seen; failures stay eligible for retry
            folderWatcher.recordOutcome(url: url, convCount: batch.conversationCount)
        }
        // conversations the user merged away or hid stay gone across re-imports
        if let store {
            let tombstoned = store.hiddenIds()
            if !tombstoned.isEmpty {
                incoming.removeAll { tombstoned.contains($0.id) }
            }
        }
        guard !incoming.isEmpty else {
            isWorking = false
            statusMessage = nil
            errorMessage = allErrors.isEmpty
                ? "No conversations found in those files."
                : allErrors.joined(separator: "\n")
            return
        }
        invalidateDerivedIndices()          // BEFORE the array changes shape
        let now = Date().timeIntervalSince1970 * 1000
        for provider in Set(incoming.map(\.provider)) {
            providerImportDates[provider] = now
        }
        if let data = try? JSONEncoder().encode(providerImportDates) {
            store?.kvSet("providerImports", data)
        }
        let r = mergeConversations(existing: conversations, incoming: incoming)
        conversations = r.merged
        do {
            try store?.upsert(conversations)
        } catch {
            RenderLog.error("import \(origin): saving to local store failed: \(error)")
            errorMessage = "Imported, but saving to the local store failed: \(error.localizedDescription). Data is in memory only."
        }
        statusMessage = "Imported \(r.added) new\(r.updated > 0 ? ", updated \(r.updated)" : "") (\(kinds.sorted().joined(separator: ", "))). Linking…"
        await rebuildAll()
        SpotlightIndexer.reindexIfNeeded(convs: conversations, store: store)
        folderWatcher.writeSnapshot(conversations)
        isWorking = false
        statusMessage = "\(conversations.count) conversations · \(edges.count) links"
        if !allErrors.isEmpty {
            errorMessage = allErrors.joined(separator: "\n")
        }
        lastImportSummary = ImportSummary(message: "\(origin): \(r.added) new, \(r.updated) updated")
    }

    func loadDemoUniverse() async {
        invalidateDerivedIndices()
        let r = mergeConversations(existing: conversations, incoming: demoConvs())
        conversations = r.merged
        try? store?.upsert(conversations)
        await rebuildAll()
        statusMessage = "\(conversations.count) conversations · \(edges.count) links"
    }

    func eraseAllData() async {
        invalidateDerivedIndices()
        do {
            try store?.deleteAll()
        } catch {
            RenderLog.error("erase: \(error)")
            errorMessage = "Erasing the local store failed: \(error.localizedDescription)"
        }
        store?.embeddingsDeleteAll()
        profile = Profile()
        store?.kvSet("profile", nil)
        summaryCache = [:]
        SpotlightIndexer.deleteAll(store: store)
        embeddingsReady = false
        insightGaps = []
        recurrence = []
        insightFocus = nil
        conversations = []
        link = nil
        edges = []
        clusters = []
        byConv = []
        axesLayout = nil
        selected = -1
        hovered = -1
        searchSet = nil
        inspectorPresented = false
        await rebuildAll()
        statusMessage = "All local data erased."
    }

    // MARK: - rebuild: link → cluster → axes → search blobs

    func rebuildAll() async {
        // every derived index is about to be recomputed; nothing stale may
        // survive into the renders that happen across this function's awaits
        invalidateDerivedIndices()
        guard !conversations.isEmpty else {
            link = nil; edges = []; clusters = []; byConv = []; axesLayout = nil
            topTerms = []; searchBlobs = []
            searchResults = []; idIndex = [:]; multiSelection = []
            lifecycles = []; duplicateGroups = []; askAnswer = nil
            gapExplanations = [:]; lifecycleFocusCluster = nil
            hiddenTombstones = store?.hiddenCount() ?? 0
            universeGeneration += 1
            return
        }
        let convs = conversations
        idIndex = Dictionary(convs.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        multiSelection = multiSelection.filter { $0 < convs.count }
        // one-time migration: stores from before the fts table get indexed
        if let store {
            statusMessage = "Indexing for search…"
            let indexed = await Task.detached(priority: .userInitiated) {
                store.ftsReindexIfNeeded(convs)
            }.value
            if indexed { RenderLog.probe("fts: reindexed \(store.ftsRowCount()) rows") }
        }
        let k = Int(maxLinksPerChat), th = linkThreshold
        let mapping = axesMapping
        statusMessage = "Linking \(convs.count) conversations by meaning…"
        let (newLink, newClusters, newByConv, newMapped, newPca, newTop, blobs, outliers) =
            await Task.detached(priority: .userInitiated) { () -> (LinkResult, [Cluster], [Int], MappedAxes?, PCAResult, [String], [String], Set<Int>) in
                let link = buildLinks(convs, k: k, threshold: th)
                let (cl, by) = buildClusters(convCount: convs.count, edges: link.edges, vecs: link.vecs)
                let pca = pcaProject(link.vecs)
                // a single wild timestamp must not stretch the time axis:
                // clamp fenced outliers to the robust range for LAYOUT only
                let fence = robustTimeOutliers(convs.map(\.created))
                var layoutConvs = convs
                for i in fence.outliers {
                    layoutConvs[i].created = max(fence.lo, min(fence.hi, layoutConvs[i].created))
                }
                let mapped = computeAxesLayoutMapped(convs: layoutConvs, pca: pca, mapping: mapping)
                let top = topTermsGlobal(link.vecs, 14)
                let blobs = convs.map { c in
                    (c.title + " " + jsSlicePrefix(c.messages.map(\.text).joined(separator: " "), 4000)).lowercased()
                }
                return (link, cl, by, mapped, pca, top, blobs, fence.outliers)
            }.value
        link = newLink
        timeOutliers = outliers

        // semantic engine: load/compute embeddings (cached in SQLite, one-time
        // per conversation), then build the active engine's candidate lists
        if linkEngine != .lexical && embedder.isAvailable {
            let embedderRef = embedder
            let storeRef = store
            statusMessage = "Preparing on-device embeddings…"
            isWorking = true
            let (vectors, questions) = await Task.detached(priority: .userInitiated) { () -> ([[Float]?], [[Float]?]) in
                let vectors = ensureEmbeddings(convs: convs, store: storeRef, embed: { c in
                    embedderRef.embedConversation(title: c.title, messages: c.messages.map(\.text))
                }, progress: { done, total in
                    Task { @MainActor [weak self] in
                        self?.statusMessage = "Embedding conversations \(done)/\(total) — one-time, cached"
                    }
                })
                let questions = ensureEmbeddings(convs: convs, cachePrefix: "q:", store: storeRef, embed: { c in
                    openingQuestion(c).flatMap { embedderRef.embedPassage($0) }
                })
                return (vectors, questions)
            }.value
            embVectors = vectors
            qVectors = questions
            embeddingsReady = true
            isWorking = false
            statusMessage = nil
        } else {
            embVectors = []
            qVectors = []
            embeddingsReady = false
            if linkEngine != .lexical && !embedder.isAvailable {
                statusMessage = "On-device embeddings unavailable — using lexical similarity."
            }
        }
        engineCands = await buildEngineCands(link: newLink)

        // edges/clusters from the ACTIVE engine + filter
        let activeEdges = filteredEdges(from: engineCands)
        let (cl2, by2) = buildClusters(convCount: convs.count, edges: activeEdges, vecs: newLink.vecs)
        edges = activeEdges
        clusters = cl2
        byConv = by2
        _ = newClusters
        _ = newByConv
        axesLayout = newMapped?.layout
        axesInfo = newMapped.map { [$0.x, $0.y, $0.z] }
        pcaCache = newPca
        topTerms = newTop
        searchBlobs = blobs
        let times = conversations.map(\.created).filter { $0 != 0 }
        ageMin = times.min() ?? 0
        ageSpan = max(1, (times.max() ?? 1) - ageMin)
        let wordLogs = conversations.map { log(1 + Double($0.words)) }
        wordLogMin = wordLogs.min() ?? 0
        wordLogSpan = max(0.001, (wordLogs.max() ?? 1) - wordLogMin)
        if selected >= conversations.count { selected = -1 }
        runSearch(filters.search)
        recomputeLinkStats()
        recomputeInsights()
        await recomputeDerived()
        universeGeneration += 1
    }

    /// Everything derived beyond links/insights: topic lifecycles, duplicate
    /// groups, the persistent profile (incremental), and the on-device AI
    /// passes (topic names, gap explanations) when the model is available.
    private func recomputeDerived() async {
        lifecycleFocusCluster = nil
        guard let link, !conversations.isEmpty else {
            lifecycles = []; duplicateGroups = []
            askAnswer = nil; gapExplanations = [:]
            return
        }
        let convs = conversations
        let vectors = embVectors
        let vecs = link.vecs
        let cls = clusters
        let now = convs.map(\.created).max() ?? 0
        let (cycles, dupes) = await Task.detached(priority: .utility) { () -> ([TopicLifecycle], [DuplicateGroup]) in
            (topicLifecycles(clusters: cls, convs: convs, vectors: vectors, vecs: vecs, now: now),
             findDuplicateGroups(convs: convs, vectors: vectors))
        }.value
        lifecycles = cycles
        duplicateGroups = dupes
        hiddenTombstones = store?.hiddenCount() ?? 0
        clusterKeys = clusters.map { c in
            hashId(c.members.compactMap { $0 < convs.count ? convs[$0].id : nil }.joined(separator: ","))
        }
        await regenerateProfile()
        startAIPasses()
    }

    // MARK: - persistent profile

    func regenerateProfile() async {
        let convs = conversations
        let prev = profile
        let storeRef = store
        let embedderRef = embedder
        let useEmbed = embedder.isAvailable
        let now = convs.map(\.created).max() ?? 0
        profile = await Task.detached(priority: .utility) { () -> Profile in
            let embed: ((String) -> [Float]?)? = useEmbed ? { text in
                let key = "u:" + hashId(text)
                if let cached = storeRef?.embeddingLoad(id: key) { return cached.vector }
                guard let v = embedderRef.embedPassage(text) else { return nil }
                storeRef?.embeddingSave(id: key, hash: "", vector: v)
                return v
            } : nil
            return buildProfile(convs: convs, previous: prev, embed: embed, now: now)
        }.value
        persistProfile()
    }

    private func persistProfile() {
        if let data = try? JSONEncoder().encode(profile) {
            store?.kvSet("profile", data)
        }
    }

    func editProfileFact(id: String, text: String) {
        profileApplyEdit(&profile, id: id, text: text)
        persistProfile()
    }

    func deleteProfileFact(id: String) {
        profileDelete(&profile, id: id)
        persistProfile()
    }

    func pinProfileFact(id: String) {
        profileTogglePin(&profile, id: id)
        persistProfile()
    }

    func confirmProfileFact(id: String) {
        profileConfirm(&profile, id: id)
        persistProfile()
    }

    /// A fact the user writes themselves — e.g. "I was born on May 5,
    /// 2007." settles every age question permanently.
    func addAuthoredFact(text: String, category: ProfileCategory) {
        profileAddAuthoredFact(&profile, text: text, category: category,
                               now: Date().timeIntervalSince1970 * 1000)
        persistProfile()
    }

    func releaseProfileFact(id: String) {
        profileRelease(&profile, id: id)
        persistProfile()
    }

    /// "Not me": permanently exclude a conversation from profile extraction
    /// — the escape hatch for anything the heuristics miss.
    func excludeConversationFromProfile(_ convId: String) {
        profileExcludeConversation(&profile, convId: convId)
        persistProfile()
        statusMessage = "Conversation excluded from your profile — its facts are gone and it will never be scanned again."
    }

    func copyProfile(budget: Int) {
        let md = profileMarkdown(profile, budget: budget,
                                 now: Date().timeIntervalSince1970 * 1000)
        guard !md.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(md, forType: .string)
        statusMessage = "About me copied — \(md.count.formatted()) chars ≈ \((md.count / 4).formatted()) tokens. Paste it at the top of any new chat."
    }

    func factSourceIndex(_ fact: ProfileFact) -> Int? {
        idIndex[fact.sourceConvId]
    }

    // MARK: - on-device AI passes

    private var aiPassTask: Task<Void, Never>? = nil
    private var clusterKeys: [String] = []

    /// Model-generated topic name if one exists, else the term label.
    func clusterDisplayName(_ i: Int) -> String {
        guard i >= 0, i < clusters.count else { return "" }
        if i < clusterKeys.count, let name = clusterNames[clusterKeys[i]] { return name }
        return clusters[i].label
    }

    private func startAIPasses() {
        guard assistant.isReady else { return }
        aiPassTask?.cancel()
        let cls = clusters
        let convs = conversations
        let gaps = insightGaps
        let keys = clusterKeys
        aiPassTask = Task { [weak self] in
            guard let self else { return }
            // topic names, biggest first, cached forever by member-id hash
            let ranked = cls.indices.sorted { cls[$0].members.count > cls[$1].members.count }.prefix(40)
            for ci in ranked {
                if Task.isCancelled { return }
                guard ci < keys.count else { continue }
                let key = keys[ci]
                if self.clusterNames[key] != nil { continue }
                if let cached = self.store?.kvGet("ai:c:\(key)") {
                    self.clusterNames[key] = String(decoding: cached, as: UTF8.self)
                    continue
                }
                let titles = cls[ci].members.prefix(8).compactMap { $0 < convs.count ? convs[$0].title : nil }
                let terms = cls[ci].label.components(separatedBy: CharacterSet(charactersIn: "·,")).map { $0.trimmingCharacters(in: .whitespaces) }
                guard let name = try? await self.assistant.nameCluster(terms: terms, titles: Array(titles)) else { continue }
                self.clusterNames[key] = name
                self.store?.kvSet("ai:c:\(key)", Data(name.utf8))
            }
            // one-sentence gap explanations, grounded in both sides
            for gap in gaps.prefix(5) {
                if Task.isCancelled { return }
                let key = "\(gap.communityA)-\(gap.communityB)"
                if self.gapExplanations[key] != nil { continue }
                guard gap.communityA < cls.count, gap.communityB < cls.count else { continue }
                let ctx = gapContext(convs: convs,
                                     sideA: cls[gap.communityA].members, sideB: cls[gap.communityB].members,
                                     labelA: cls[gap.communityA].label, labelB: cls[gap.communityB].label,
                                     budget: 2600)
                if let sentence = try? await self.assistant.explainGap(context: ctx) {
                    self.gapExplanations[key] = sentence
                }
            }
        }
    }

    /// Grounded answer over the current search results.
    func ask() {
        let question = filters.search.trimmingCharacters(in: .whitespaces)
        guard !question.isEmpty, assistant.isReady, !searchResults.isEmpty, !isAsking else { return }
        isAsking = true
        askAnswer = nil
        askCitations = []
        let top = Array(searchResults.prefix(8).map(\.index))
        let convs = conversations
        Task { [weak self] in
            guard let self else { return }
            let (ctx, included) = groundingContext(convs: convs, indices: top, budget: 5200)
            do {
                let text = try await self.assistant.answer(question: question, context: ctx)
                self.askAnswer = text
                self.askCitations = citationIndices(in: text, count: included.count).map { included[$0 - 1] }
            } catch {
                self.askAnswer = "The on-device model couldn't answer (\(error.localizedDescription))."
            }
            self.isAsking = false
        }
    }

    /// One-line conversation summary for the inspector, cached by content.
    var summaryCache: [String: String] = [:]
    func requestSummary(_ i: Int) {
        guard assistant.isReady, i >= 0, i < conversations.count else { return }
        let conv = conversations[i]
        let key = embeddingContentHash(conv)
        guard summaryCache[key] == nil else { return }
        if let cached = store?.kvGet("ai:s:\(key)") {
            summaryCache[key] = String(decoding: cached, as: UTF8.self)
            return
        }
        summaryCache[key] = ""     // in flight
        let opening = conv.messages.first { $0.role == .user }.flatMap { cleanUserUnit($0.text) } ?? conv.title
        let outcome = conv.messages.last { $0.role == .assistant }.flatMap { cleanOutcome($0.text) } ?? ""
        Task { [weak self] in
            guard let self else { return }
            if let s = try? await self.assistant.summarize(
                title: conv.title,
                opening: String(opening.prefix(500)),
                outcome: String(outcome.prefix(500))) {
                self.summaryCache[key] = s
                self.store?.kvSet("ai:s:\(key)", Data(s.utf8))
            } else {
                self.summaryCache[key] = nil
            }
        }
    }
    func summaryFor(_ i: Int) -> String? {
        guard i >= 0, i < conversations.count else { return nil }
        let s = summaryCache[embeddingContentHash(conversations[i])]
        return (s?.isEmpty ?? true) ? nil : s
    }

    // MARK: - duplicates + hide/restore

    func mergeDuplicates(_ group: DuplicateGroup) async {
        await hideConvs(group.members.dropFirst().compactMap { $0 < conversations.count ? conversations[$0] : nil },
                        reason: "duplicate")
    }

    func mergeAllDuplicates() async {
        var losers: [Conversation] = []
        for g in duplicateGroups {
            losers += g.members.dropFirst().compactMap { $0 < conversations.count ? conversations[$0] : nil }
        }
        await hideConvs(losers, reason: "duplicate")
    }

    func hideConversations(_ indices: [Int]) async {
        await hideConvs(indices.compactMap { $0 >= 0 && $0 < conversations.count ? conversations[$0] : nil },
                        reason: "hidden")
    }

    private func hideConvs(_ convs: [Conversation], reason: String) async {
        guard !convs.isEmpty else { return }
        do {
            try store?.hide(convs, reason: reason, ts: Date().timeIntervalSince1970 * 1000)
        } catch {
            RenderLog.error("hide: \(error)")
            errorMessage = "Hiding failed: \(error.localizedDescription)"
            return
        }
        invalidateDerivedIndices()          // BEFORE the array shrinks
        let ids = Set(convs.map(\.id))
        conversations.removeAll { ids.contains($0.id) }
        await rebuildAll()
        statusMessage = "\(convs.count) conversation\(convs.count == 1 ? "" : "s") \(reason == "duplicate" ? "merged away" : "hidden") — restorable from the Export menu."
    }

    func restoreHidden() async {
        guard let store else { return }
        do {
            let restored = try store.restoreAllHidden()
            guard !restored.isEmpty else { return }
            invalidateDerivedIndices()      // BEFORE the array grows
            let r = mergeConversations(existing: conversations, incoming: restored)
            conversations = r.merged
            try store.upsert(conversations)
            await rebuildAll()
            statusMessage = "Restored \(restored.count) hidden conversation\(restored.count == 1 ? "" : "s")."
        } catch {
            RenderLog.error("restore: \(error)")
            errorMessage = "Restore failed: \(error.localizedDescription)"
        }
    }

    // MARK: - lifecycle focus

    func focusLifecycle(_ cycle: TopicLifecycle) {
        if lifecycleFocusCluster == cycle.cluster {
            lifecycleFocusCluster = nil
            insightFocus = nil
            if let saved = lifecycleSavedFilters {
                (filters.timeMin, filters.timeMax) = saved
            }
            lifecycleSavedFilters = nil
        } else {
            guard cycle.cluster < clusters.count else { return }
            if lifecycleSavedFilters == nil {
                lifecycleSavedFilters = (filters.timeMin, filters.timeMax)
            }
            lifecycleFocusCluster = cycle.cluster
            insightFocus = InsightFocus(communities: [cycle.cluster], bridge: nil,
                                        members: clusters[cycle.cluster].members)
            filters.timeMin = cycle.firstTs
            filters.timeMax = cycle.lastTs
        }
        drawGeneration += 1
    }

    // MARK: - time-lapse playback

    func toggleTimelapse() {
        if timelapseActive {
            stopTimelapse(restore: true)
        } else {
            startTimelapse()
        }
    }

    private func startTimelapse() {
        guard !conversations.isEmpty, ageSpan > 1 else { return }
        if timelapseSavedFilters == nil {
            timelapseSavedFilters = (filters.timeMin, filters.timeMax)
        }
        timelapseActive = true
        let start = ageMin
        let span = ageSpan
        timelapseTask = Task { [weak self] in
            var playhead = start
            // ~24 s across the whole archive at 1×, 30 fps of visibility updates
            while !Task.isCancelled, playhead <= start + span {
                guard let self else { return }
                playhead += span / (24.0 * 30.0) * self.timelapseSpeed
                self.filters.timeMin = 0
                self.filters.timeMax = playhead
                self.drawGeneration += 1
                try? await Task.sleep(for: .milliseconds(33))
            }
            if !Task.isCancelled {
                self?.stopTimelapse(restore: true)
            }
        }
    }

    func stopTimelapse(restore: Bool) {
        timelapseTask?.cancel()
        timelapseTask = nil
        timelapseActive = false
        if restore, let saved = timelapseSavedFilters {
            (filters.timeMin, filters.timeMax) = saved
        }
        timelapseSavedFilters = nil
        drawGeneration += 1
    }

    /// Candidate lists for the active engine (TF-IDF cands are the fallback).
    private func buildEngineCands(link: LinkResult) async -> [[(j: Int, s: Double)]] {
        guard embeddingsReady, linkEngine != .lexical else { return link.cands }
        let vectors = embVectors
        let cands = link.cands
        let vecs = link.vecs
        let engine = linkEngine
        return await Task.detached(priority: .userInitiated) {
            engine == .semantic ? semanticCands(vectors)
                                : blendedCands(tfidf: cands, vecs: vecs, vectors: vectors)
        }.value
    }

    /// The active filter: disparity significance (primary) or raw threshold.
    private func filteredEdges(from cands: [[(j: Int, s: Double)]]) -> [Edge] {
        if useSignificance {
            let all = edgesFrom(cands, k: Int(maxLinksPerChat), threshold: 0.03)
            return disparityFilter(all, convCount: conversations.count, alpha: significance)
        }
        return edgesFrom(cands, k: Int(maxLinksPerChat), threshold: linkThreshold)
    }

    /// Structural gaps + recurring questions (Insights panel).
    private func recomputeInsights() {
        insightFocus = nil
        guard embeddingsReady, !clusters.isEmpty else {
            insightGaps = []
            recurrence = []
            return
        }
        let centroids = communityCentroids(clusters: clusters, vectors: embVectors)
        let vectors = embVectors
        insightGaps = structuralGaps(
            clusters: clusters, edges: edges,
            centroidSimilarity: { a, b in
                guard let ca = centroids[a], let cb = centroids[b] else { return 0 }
                return embeddingCosine(ca, cb)
            },
            pairSimilarity: { a, b in
                guard let va = vectors[a], let vb = vectors[b] else { return 0 }
                return embeddingCosine(va, vb)
            },
            minMembers: 3, minCentroidSimilarity: 0.5, top: 5)
        recurrence = Array(recurrenceGroups(convs: conversations, questionVectors: qVectors,
                                            cutoff: Self.recurrenceCutoff, minCount: 3).prefix(8))
    }

    func focusInsightGap(_ gap: StructuralGap) {
        let members = clusters[gap.communityA].members + clusters[gap.communityB].members
        let focus = InsightFocus(communities: [gap.communityA, gap.communityB],
                                 bridge: gap.bridge.map { ($0.a, $0.b) }, members: members)
        insightFocus = insightFocus == focus ? nil : focus
        drawGeneration += 1
    }

    func focusRecurrence(_ group: RecurrenceGroup) {
        let focus = InsightFocus(communities: [], bridge: nil, members: group.members)
        insightFocus = insightFocus == focus ? nil : focus
        drawGeneration += 1
    }

    private func recomputeLinkStats() {
        guard let link, !conversations.isEmpty else { linkStats = LinkStats(); return }
        var degree = [Int](repeating: 0, count: conversations.count)
        for e in edges {
            degree[e.a] += 1
            degree[e.b] += 1
        }
        let unlinked = degree.filter { $0 == 0 }.count
        var stats = LinkStats()
        stats.linkCount = edges.count
        stats.unlinkedPercent = Int((Double(unlinked) / Double(conversations.count) * 100).rounded())
        stats.clusterCount = clusters.count
        if let e = edges.min(by: { $0.w < $1.w }) {
            stats.weakest = (conversations[e.a].title, conversations[e.b].title, e.w,
                             sharedTopTerms(link.vecs[e.a], link.vecs[e.b], 4))
        }
        let k = max(1, Int(maxLinksPerChat))
        let active = engineCands.isEmpty ? link.cands : engineCands
        let nth = active.compactMap { $0.count >= k ? $0[k - 1].s : nil }
        stats.avgNthSim = nth.isEmpty ? nil : nth.reduce(0, +) / Double(nth.count)
        linkStats = stats
    }

    /// Threshold/K changed: refilter edges from cached candidates without re-tokenizing.
    func relink() {
        relinkTask?.cancel()
        relinkTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !Task.isCancelled, let link = self.link else { return }
            let newEdges = self.filteredEdges(from: self.engineCands.isEmpty ? link.cands : self.engineCands)
            let (cl, by) = buildClusters(convCount: self.conversations.count, edges: newEdges, vecs: link.vecs)
            self.edges = newEdges
            self.clusters = cl
            self.byConv = by
            if self.filters.cluster >= cl.count { self.filters.cluster = -1 }
            self.recomputeLinkStats()
            self.recomputeInsights()
            await self.recomputeDerived()
            self.drawGeneration += 1
            self.statusMessage = "\(self.conversations.count) conversations · \(newEdges.count) links"
        }
    }

    // MARK: - filters / search / selection

    func nodeVisible(_ i: Int) -> Bool {
        guard i < conversations.count else { return false }
        let c = conversations[i]
        if !filters.providers.isEmpty && !filters.providers.contains(c.provider) { return false }
        if c.created < filters.timeMin || c.created > filters.timeMax { return false }
        if filters.cluster >= 0 && (i >= byConv.count || byConv[i] != filters.cluster) { return false }
        return true
    }

    /// Blended search: FTS5 over every message (phrases, prefix, AND/OR/NOT,
    /// bm25-ranked with snippets) fused with semantic ranking of the cached
    /// conversation embeddings, so conceptually relevant chats surface even
    /// with zero shared vocabulary. Fast enough to run per keystroke — the
    /// measured latency shows in the results panel.
    func runSearch(_ q: String) {
        filters.search = q
        let query = q.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            searchSet = nil
            searchResults = []
            searchLatencyMS = nil
            drawGeneration += 1
            return
        }
        askAnswer = nil
        askCitations = []
        let t0 = CACurrentMediaTime()
        var lexical: [(index: Int, score: Double, snippet: String, matchCount: Int)] = []
        if let store {
            for hit in store.ftsSearch(query, limit: 60) {
                if let i = idIndex[hit.convId], i < conversations.count {
                    lexical.append((i, hit.score, hit.snippet, hit.matchCount))
                }
            }
        } else {
            // no store (headless harness): degrade to the old substring scan
            let lq = query.lowercased()
            for (i, blob) in searchBlobs.enumerated() where blob.contains(lq) {
                lexical.append((i, 1, "", 1))
            }
        }
        var semantic: [(index: Int, s: Double)] = []
        if embeddingsReady, embedder.isAvailable, let qv = embedder.embedPassage(query) {
            semantic = semanticSearchScores(queryVector: qv, vectors: embVectors)
        }
        searchResults = blendSearchRanking(lexical: lexical, semantic: semantic)
        searchSet = Set(searchResults.map(\.index))
        searchLatencyMS = (CACurrentMediaTime() - t0) * 1000
        drawGeneration += 1
    }

    func select(_ i: Int) {
        selected = i
        inspectorPresented = i >= 0
        drawGeneration += 1
    }

    /// Bounds-safe access for views. Any STORED index can be stale at render
    /// time: derived state is recomputed asynchronously, so a view can render
    /// between a `conversations` mutation and the rebuild that follows.
    /// Views route every index through this and render nothing on nil —
    /// they must be incapable of trapping.
    func conversation(_ i: Int) -> Conversation? {
        i >= 0 && i < conversations.count ? conversations[i] : nil
    }

    /// Clear EVERY piece of derived state that stores conversation indices —
    /// synchronously, in the same main-actor turn, BEFORE `conversations`
    /// mutates. The crash class this kills: hideConvs shortened the array and
    /// awaited rebuildAll; SwiftUI re-rendered against the short array while
    /// insightGaps still held indices into the old one ("Index out of range"
    /// in bridgeButton).
    func invalidateDerivedIndices() {
        insightGaps = []
        recurrence = []
        insightFocus = nil
        lifecycles = []
        lifecycleFocusCluster = nil
        if let saved = lifecycleSavedFilters {
            (filters.timeMin, filters.timeMax) = saved
            lifecycleSavedFilters = nil
        }
        duplicateGroups = []
        gapExplanations = [:]
        searchResults = []
        searchSet = nil
        searchLatencyMS = nil
        askAnswer = nil
        askCitations = []
        multiSelection = []
        packMembers = []
        packPresented = false
        selected = -1
        hovered = -1
        inspectorPresented = false
        // the graph's own index-bearing structures (edges reference node
        // slots; clusters/byConv reference conversations)
        link = nil
        edges = []
        clusters = []
        byConv = []
        clusterKeys = []
        drawGeneration += 1
    }

    /// Deep link from a Spotlight result (⌘Space → conversation).
    func selectById(_ id: String) {
        guard let i = idIndex[id] else { return }
        select(i)
    }

    var visibleCount: Int {
        (0..<conversations.count).filter(nodeVisible).count
    }

    struct SourceFreshness: Identifiable {
        var id: String { provider }
        let provider: String
        let count: Int
        let newest: Double            // newest conversation timestamp (ms)
        let lastImport: Double?       // when an export was last imported (ms)
        var staleDays: Int {
            max(0, Int((Date().timeIntervalSince1970 * 1000 - newest) / 86_400_000))
        }
        var isStale: Bool { staleDays > 30 }
    }

    /// Per-provider freshness: the thing the user otherwise has no way to
    /// know — how old each provider's newest conversation is.
    var sourceFreshness: [SourceFreshness] {
        var newest: [String: Double] = [:]
        var counts: [String: Int] = [:]
        for c in conversations {
            counts[c.provider, default: 0] += 1
            newest[c.provider] = max(newest[c.provider] ?? 0, max(c.created, c.updated))
        }
        return counts.keys.sorted { counts[$0]! != counts[$1]! ? counts[$0]! > counts[$1]! : $0 < $1 }
            .map { SourceFreshness(provider: $0, count: counts[$0]!, newest: newest[$0] ?? 0,
                                   lastImport: providerImportDates[$0]) }
    }

    /// How to get a fresh export, per provider.
    static func exportInstructions(_ provider: String) -> String {
        switch provider {
        case "chatgpt": return "ChatGPT: Settings → Data Controls → Export data"
        case "claude": return "Claude: Settings → Privacy → Export data"
        case "gemini": return "takeout.google.com → My Activity → Gemini Apps → JSON"
        default: return "Request a fresh export from \(provider) and drop it in the watched folder"
        }
    }

    var providerCounts: [(provider: String, count: Int)] {
        var counts: [String: Int] = [:]
        for c in conversations { counts[c.provider, default: 0] += 1 }
        return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { ($0.key, $0.value) }
    }

    /// Similar conversations for the inspector (≥12%, top 8) — same rule as the web reader.
    func similarConversations(to i: Int) -> [(index: Int, score: Double)] {
        guard let link, i >= 0, i < link.cands.count else { return [] }
        return link.cands[i].filter { $0.s >= 0.12 }.prefix(8).map { ($0.j, $0.s) }
    }

    // MARK: - exports

    func exportSnapshot(to url: URL) {
        guard let data = try? snapshotJSON(conversations) else { return }
        try? data.write(to: url)
        statusMessage = "Snapshot saved."
    }

    func exportObsidianVault(to url: URL) {
        guard let link else { return }
        let vault = obsidianVaultZip(convs: conversations, link: link, clusters: clusters)
        try? vault.write(to: url)
        statusMessage = "Exported \(conversations.count + 1) markdown notes — unzip into an Obsidian vault."
    }

    func copyAsMarkdown(_ i: Int) {
        guard i >= 0, i < conversations.count else { return }
        let md = convToMarkdown(conversations[i], related: nil)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(md, forType: .string)
        statusMessage = "Copied conversation as Markdown"
    }

    // MARK: - context packs

    func presentPack(members: [Int], label: String) {
        let valid = members.filter { $0 >= 0 && $0 < conversations.count }
        guard !valid.isEmpty else { return }
        packMembers = valid
        packLabel = label
        packPresented = true
    }

    /// Build off-main. Unit vectors for the dedup persist in the store's
    /// embeddings table under a "u:" prefix keyed by content hash, so budget
    /// switches and repeat packs skip the embedding cost entirely.
    func buildPack(budget: Int) async -> ContextPack {
        let convs = packMembers.compactMap { conversation($0) }
        let label = packLabel
        let embedderRef = embedder
        let storeRef = store
        let useEmbed = embedder.isAvailable
        return await Task.detached(priority: .userInitiated) {
            let embed: ((String) -> [Float]?)? = useEmbed ? { text in
                let key = "u:" + hashId(text)
                if let cached = storeRef?.embeddingLoad(id: key) { return cached.vector }
                guard let v = embedderRef.embedPassage(text) else { return nil }
                storeRef?.embeddingSave(id: key, hash: "", vector: v)
                return v
            } : nil
            return buildContextPack(convs: convs, label: label, budget: budget, embed: embed)
        }.value
    }

    func toggleMultiSelect(_ i: Int) {
        guard i >= 0, i < conversations.count else { return }
        if multiSelection.remove(i) == nil { multiSelection.insert(i) }
        drawGeneration += 1
    }

    func clearMultiSelect() {
        guard !multiSelection.isEmpty else { return }
        multiSelection = []
        drawGeneration += 1
    }
}
