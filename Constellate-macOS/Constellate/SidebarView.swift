import SwiftUI
import ConstellateCore

struct SidebarView: View {
    @Bindable var model: AppModel
    @State private var showLinkHelp = false

    var body: some View {
        ScrollViewReader { proxy in
            List {
                viewSection
                linksSection
                insightsSection
                lifecyclesSection
                duplicatesSection
                axesSection
                providersSection
                sourcesSection
                clustersSection
                folderSyncSection
                statisticsSection
            }
            .listStyle(.sidebar)
            .navigationTitle("Constellate")
            .onAppear {
                model.scrollSidebar = { id in
                    withAnimation { proxy.scrollTo(id, anchor: .top) }
                }
            }
        }
    }

    // MARK: View

    private var viewSection: some View {
        Section("View") {
            Picker("Layout", selection: $model.layoutMode) {
                ForEach(LayoutMode.allCases) { mode in
                    Label(mode.label, systemImage: mode.symbol).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Picker(selection: $model.colorMode) {
                ForEach(ColorMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            } label: {
                Label("Color by", systemImage: "paintpalette")
            }
            .onChange(of: model.colorMode) { redraw() }

            if model.colorMode.isContinuous {
                // two-anchor ramp, interpolated in OKLab (see ColorMath.swift)
                HStack(spacing: 14) {
                    ColorPicker("Low", selection: hexBinding(\.gradientLowHex))
                    ColorPicker("High", selection: hexBinding(\.gradientHighHex))
                }
                .controlSize(.small)
                .font(.caption)
            }

            Toggle(isOn: $model.showLabels) {
                Label("Labels", systemImage: "textformat")
            }
            .onChange(of: model.showLabels) { redraw() }

            Toggle(isOn: $model.showLinks) {
                Label("Show links", systemImage: "point.3.connected.trianglepath.dotted")
            }
            .onChange(of: model.showLinks) { redraw() }

            settingSlider("Edge brightness ×\(model.edgeLuminance.formatted(.number.precision(.fractionLength(2))))",
                          value: $model.edgeLuminance, range: 0.25...3, step: 0.05) { redraw() }
            settingSlider("Edge width \(model.edgeWidth.formatted(.number.precision(.fractionLength(1)))) px",
                          value: $model.edgeWidth, range: 1...4, step: 0.5) { redraw() }
            settingSlider("Node brightness ×\(model.nodeLuminance.formatted(.number.precision(.fractionLength(2))))",
                          value: $model.nodeLuminance, range: 0.4...2, step: 0.05) { redraw() }
            settingSlider("Node size ×\(model.nodeSizeScale.formatted(.number.precision(.fractionLength(2))))",
                          value: $model.nodeSizeScale, range: 0.5...2.5, step: 0.05) { redraw() }
            settingSlider("Glow ×\(model.glowIntensity.formatted(.number.precision(.fractionLength(2))))",
                          value: $model.glowIntensity, range: 0...2.5, step: 0.05) { redraw() }

            Toggle("Invert horizontal drag", isOn: $model.invertOrbitX)
                .onChange(of: model.invertOrbitX) { redraw() }
            Toggle("Invert vertical drag", isOn: $model.invertOrbitY)
                .onChange(of: model.invertOrbitY) { redraw() }
        }
    }

    // MARK: Links

    private var linksSection: some View {
        Section {
            Picker("Engine", selection: $model.linkEngine) {
                ForEach(LinkEngine.allCases) { engine in
                    Text(engine.label).tag(engine)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: model.linkEngine) { model.engineChanged() }

            if model.linkEngine != .lexical && !model.embedder.isAvailable {
                Text("On-device embeddings unavailable — falling back to lexical similarity.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 6) {
                presetButton("Strict", alpha: 0.30, k: 3)
                presetButton("Balanced", alpha: 0.35, k: 4)
                presetButton("Loose", alpha: 0.45, k: 8)
            }

            if model.useSignificance {
                settingSlider("Significance α ≤ \(model.significance.formatted(.number.precision(.fractionLength(2)))) — lower is stricter",
                              value: $model.significance, range: 0.01...0.5, step: 0.01) { model.relink(); model.persistViewSettings() }
            } else {
                settingSlider("Link strength ≥ \(model.linkThreshold.formatted(.number.precision(.fractionLength(2))))",
                              value: $model.linkThreshold, range: 0.03...0.55, step: 0.01) { model.relink(); model.persistViewSettings() }
            }
            Toggle("Advanced: raw similarity threshold", isOn: Binding(
                get: { !model.useSignificance },
                set: { model.useSignificance = !$0; model.relink(); model.persistViewSettings() }))
                .font(.caption)

            Text("\(model.linkStats.linkCount) links · \(model.linkStats.unlinkedPercent)% unlinked · \(model.linkStats.clusterCount) topics")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if let weak = model.linkStats.weakest {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Weakest link at this setting (\(weak.w.formatted(.number.precision(.fractionLength(2)))))")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                    Text(weak.a)
                        .font(.caption2)
                        .lineLimit(1)
                    Text(weak.b)
                        .font(.caption2)
                        .lineLimit(1)
                    Text(weak.shared.isEmpty
                         ? "no shared vocabulary — linked by meaning"
                         : "shares: \(weak.shared.joined(separator: " · "))")
                        .font(.caption2.italic())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .padding(7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.5)))
            }

            settingSlider("Max links per chat: \(Int(model.maxLinksPerChat))",
                          value: $model.maxLinksPerChat, range: 1...10, step: 1) { model.relink(); model.persistViewSettings() }

            if let avg = model.linkStats.avgNthSim {
                Text("avg similarity of each chat's link #\(Int(model.maxLinksPerChat)): \(avg.formatted(.number.precision(.fractionLength(3))))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack(spacing: 5) {
                Text("Links")
                Button {
                    showLinkHelp.toggle()
                } label: {
                    Image(systemName: "questionmark.circle")
                }
                .buttonStyle(.plain)
                .help("How linking works")
                .popover(isPresented: $showLinkHelp, arrowEdge: .trailing) {
                    Text("""
                    **Engines.** Lexical compares the actual words two chats share \
                    (great for names and rare identifiers). Semantic compares meaning \
                    using an on-device Apple model, so “learning guitar chords” and \
                    “where to start with music theory” can link without sharing words. Blended \
                    averages the two, and won the head-to-head on this corpus.

                    **Significance** replaces the old fixed cutoff. Instead of asking \
                    “is this link above 0.18?”, it asks “is this link a bigger share \
                    of this chat’s connections than chance would give it?” (the \
                    disparity-filter backbone test). Lower α keeps only links that are \
                    hard to explain away; a chat with a single link always keeps it.

                    **Max links per chat** is only a density cap — best links first. \
                    Noise enters by raising α (or lowering the raw threshold in \
                    Advanced), never by raising the cap.
                    """)
                    .font(.callout)
                    .frame(width: 340)
                    .padding(14)
                }
            }
        }
    }

    // MARK: Insights

    @ViewBuilder
    private var insightsSection: some View {
        Section("Insights") {
            if !model.embeddingsReady {
                Text(model.embedder.isAvailable
                     ? "Insights appear after the one-time embedding pass."
                     : "Insights need on-device embeddings, which are unavailable.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let reason = model.assistant.unavailableReason {
                Label {
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(5)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "sparkles").foregroundStyle(.tertiary)
                }
            }
            // About me — the persistent profile
            HStack(spacing: 6) {
                Button {
                    model.profilePresented = true
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("About me — \(model.profile.facts.filter(\.isActive).count) facts",
                              systemImage: "person.text.rectangle")
                        Text("Your standing context, extracted from your own words. Review, curate, and paste into any new chat.")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .buttonStyle(.plain)
                Spacer()
                Button("Copy") {
                    model.copyProfile(budget: AppModel.profileBudgets[1])
                }
                .controlSize(.small)
                .disabled(model.profile.facts.filter(\.isActive).isEmpty)
                .help("Copy the paste-ready About-me block (Standard size)")
            }
        }
        if !model.insightGaps.isEmpty {
            Section("Blind spots — near in meaning, never linked") {
                ForEach(Array(model.insightGaps.enumerated()), id: \.offset) { _, gap in
                    gapRow(gap)
                }
            }
            .id("insights")
        }
        if !model.recurrence.isEmpty {
            Section("Recurring questions") {
                ForEach(Array(model.recurrence.enumerated()), id: \.offset) { _, group in
                    recurrenceRow(group)
                }
            }
            .id("insights-recurrence")
        }
    }

    @ViewBuilder
    private func gapRow(_ gap: StructuralGap) -> some View {
        let selected = model.insightFocus?.communities == [gap.communityA, gap.communityB]
        if gap.communityA < model.clusters.count, gap.communityB < model.clusters.count {
        Button {
            model.focusInsightGap(gap)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(model.clusterDisplayName(gap.communityA))  ×  \(model.clusterDisplayName(gap.communityB))")
                    .font(.caption2)
                    .lineLimit(2)
                Text("\(Int((gap.centroidSimilarity * 100).rounded()))% similar · \(gap.observedEdges) of \(gap.expectedEdges.formatted(.number.precision(.fractionLength(1)))) expected links")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                if let why = model.gapExplanations["\(gap.communityA)-\(gap.communityB)"] {
                    Text(why)
                        .font(.caption2.italic())
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let bridge = gap.bridge {
                    HStack(spacing: 4) {
                        bridgeButton(bridge.a)
                        Text("↔").font(.caption2).foregroundStyle(.tertiary)
                        bridgeButton(bridge.b)
                    }
                }
            }
            .padding(5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(selected ? Color.accentColor.opacity(0.18) : Color.clear))
        }
        .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func bridgeButton(_ i: Int) -> some View {
        // stored indices can be stale mid-rebuild; render nothing rather than trap
        if let conv = model.conversation(i) {
            Button {
                model.select(i)
            } label: {
                Text(conv.title)
                    .font(.caption2)
                    .lineLimit(1)
                    .underline()
            }
            .buttonStyle(.plain)
            .help(conv.title)
        }
    }

    private func recurrenceRow(_ group: RecurrenceGroup) -> some View {
        let selected = model.insightFocus?.members == group.members
        let fmt = Date.FormatStyle().month(.abbreviated).year()
        let range = "\(Date(timeIntervalSince1970: group.firstTs / 1000).formatted(fmt))–\(Date(timeIntervalSince1970: group.lastTs / 1000).formatted(fmt))"
        return Button {
            model.focusRecurrence(group)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(group.question)
                    .font(.caption2)
                    .lineLimit(2)
                Text("asked \(group.members.count)× across \(group.providers.joined(separator: ", ")) · \(range)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                if selected {
                    ForEach(group.members.prefix(6), id: \.self) { m in
                        bridgeButton(m)
                    }
                    Button {
                        model.presentPack(members: group.members, label: group.question)
                    } label: {
                        Label("Context pack from these", systemImage: "doc.on.clipboard")
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.mini)
                    .help("Compress every ask of this question into one primer to paste into a fresh chat")
                }
            }
            .padding(5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(selected ? Color.accentColor.opacity(0.18) : Color.clear))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Context pack from this recurring question…") {
                model.presentPack(members: group.members, label: group.question)
            }
        }
    }

    // MARK: Topic lifecycles

    @State private var lifecycleSort = 0
    private var sortedCycles: [TopicLifecycle] {
        switch lifecycleSort {
        case 1: return model.lifecycles.sorted { $0.lastTs != $1.lastTs ? $0.lastTs > $1.lastTs : $0.cluster < $1.cluster }
        case 2: return model.lifecycles.sorted { $0.drift != $1.drift ? $0.drift > $1.drift : $0.cluster < $1.cluster }
        default: return model.lifecycles.sorted { $0.burstIntensity != $1.burstIntensity ? $0.burstIntensity > $1.burstIntensity : $0.cluster < $1.cluster }
        }
    }

    @ViewBuilder
    private var lifecyclesSection: some View {
        if !model.lifecycles.isEmpty {
            Section("Topic lifecycles — into, done with, changed") {
                Picker("Sort", selection: $lifecycleSort) {
                    Text("Burst").tag(0)
                    Text("Recent").tag(1)
                    Text("Drift").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                ForEach(sortedCycles.prefix(14), id: \.cluster) { cycle in
                    lifecycleRow(cycle)
                }
            }
        }
    }

    private func statusColor(_ s: TopicStatus) -> Color {
        switch s {
        case .alive: return .green
        case .dormant: return .orange
        case .dead: return Color(nsColor: .tertiaryLabelColor)
        }
    }

    private func lifecycleRow(_ cycle: TopicLifecycle) -> some View {
        let selected = model.lifecycleFocusCluster == cycle.cluster
        let fmt = Date.FormatStyle().month(.abbreviated).year(.twoDigits)
        func d(_ ms: Double) -> String { Date(timeIntervalSince1970: ms / 1000).formatted(fmt) }
        var meta = "\(d(cycle.firstTs))–\(d(cycle.lastTs))"
        if cycle.burstIntensity > 0 { meta += " · burst \(d(cycle.burstStart))" }
        return Button {
            model.focusLifecycle(cycle)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Circle().fill(statusColor(cycle.status)).frame(width: 7, height: 7)
                    Text(model.clusterDisplayName(cycle.cluster))
                        .font(.caption2)
                        .lineLimit(1)
                    Spacer()
                    Text(cycle.status.rawValue)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                SparklineView(values: cycle.sparkline)
                    .frame(height: 13)
                Text(meta)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                if cycle.drift > 0.25, !(cycle.termsEntered.isEmpty && cycle.termsLeft.isEmpty) {
                    Text("drift \(Int((cycle.drift * 100).rounded()))%"
                         + (cycle.termsEntered.isEmpty ? "" : " · in: \(cycle.termsEntered.joined(separator: ", "))")
                         + (cycle.termsLeft.isEmpty ? "" : " · out: \(cycle.termsLeft.joined(separator: ", "))"))
                        .font(.caption2.italic())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(selected ? Color.accentColor.opacity(0.18) : Color.clear))
        }
        .buttonStyle(.plain)
        .help("Click to highlight this topic and brush the timeline to its active window")
    }

    // MARK: Duplicates

    @ViewBuilder
    private var duplicatesSection: some View {
        if !model.duplicateGroups.isEmpty {
            Section("Duplicates — same chat imported twice") {
                let extra = model.duplicateGroups.reduce(0) { $0 + $1.members.count - 1 }
                HStack {
                    Text("\(model.duplicateGroups.count) groups · \(extra) redundant")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Merge all") {
                        Task { await model.mergeAllDuplicates() }
                    }
                    .controlSize(.small)
                    .help("Keep the fullest copy of each group; the rest hide (restorable from the Export menu)")
                }
                ForEach(Array(model.duplicateGroups.prefix(12).enumerated()), id: \.offset) { _, group in
                    duplicateRow(group)
                }
            }
        }
    }

    private func duplicateRow(_ group: DuplicateGroup) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text("×\(group.members.count)")
                    .font(.caption2.weight(.semibold))
                Text(group.exact ? "identical" : "\((group.similarity * 100).formatted(.number.precision(.fractionLength(1))))% similar")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Merge") {
                    Task { await model.mergeDuplicates(group) }
                }
                .controlSize(.mini)
            }
            if let first = group.members.first, let conv = model.conversation(first) {
                Text(conv.title)
                    .font(.caption2)
                    .lineLimit(1)
            }
            ForEach(group.members, id: \.self) { m in
                bridgeButton(m)
            }
        }
        .padding(5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.4)))
    }

    private func presetButton(_ name: String, alpha: Double, k: Double) -> some View {
        let active = model.useSignificance && abs(model.significance - alpha) < 0.001 && model.maxLinksPerChat == k
        return Button(name) {
            model.useSignificance = true
            model.significance = alpha
            model.maxLinksPerChat = k
            model.relink()
            model.persistViewSettings()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(active ? Color.accentColor : nil)
    }

    private func redraw() {
        model.persistViewSettings()
        model.drawGeneration += 1
    }

    private func settingSlider(_ title: String, value: Binding<Double>,
                               range: ClosedRange<Double>, step: Double,
                               onChange: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Slider(value: value, in: range, step: step)
                .onChange(of: value.wrappedValue) { onChange() }
        }
    }

    /// Standard color well bound to a persisted hex setting.
    private func hexBinding(_ keyPath: ReferenceWritableKeyPath<AppModel, String>) -> Binding<Color> {
        Binding(
            get: { Color(nsColor: NSColor(hexRGBString: model[keyPath: keyPath]) ?? .gray) },
            set: {
                model[keyPath: keyPath] = NSColor($0).hexRGBString
                redraw()
            })
    }

    // MARK: Axes mapping

    private var axesSection: some View {
        Section("Axes (axes layout)") {
            axisPicker("X", \.x)
            axisPicker("Y", \.y)
            axisPicker("Z", \.z)
            if !model.timeOutliers.isEmpty {
                Text("\(model.timeOutliers.count) conversation\(model.timeOutliers.count == 1 ? " has an" : "s have") unreliable date\(model.timeOutliers.count == 1 ? "" : "s") — clamped on the time axis so the scale stays honest.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func axisPicker(_ label: String, _ keyPath: WritableKeyPath<AxesMapping, AxisField>) -> some View {
        Picker(label, selection: Binding(
            get: { model.axesMapping[keyPath: keyPath] },
            set: { model.axesMapping[keyPath: keyPath] = $0; model.remapAxes() })) {
            ForEach(AxisField.allCases, id: \.self) { field in
                Text(field.label).tag(field)
            }
        }
    }

    // MARK: Providers

    private var providersSection: some View {
        Section("Providers") {
            ForEach(model.providerCounts, id: \.provider) { entry in
                let isOn = Binding<Bool>(
                    get: { model.filters.providers.isEmpty || model.filters.providers.contains(entry.provider) },
                    set: { on in toggleProvider(entry.provider, on: on) }
                )
                Toggle(isOn: isOn) {
                    HStack(spacing: 7) {
                        ColorPicker("", selection: providerColorBinding(entry.provider))
                            .labelsHidden()
                            .controlSize(.mini)
                            .frame(width: 22)
                            .help("Node color for \(entry.provider)")
                        Text(entry.provider)
                            .lineLimit(1)
                        Spacer()
                        Text("\(entry.count)")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private func providerColorBinding(_ provider: String) -> Binding<Color> {
        Binding(
            get: { Color(nsColor: model.effectiveProviderColor(provider)) },
            set: {
                model.providerColorOverrides[provider] = NSColor($0).hexRGBString
                redraw()
            })
    }

    private func toggleProvider(_ provider: String, on: Bool) {
        let all = Set(model.providerCounts.map(\.provider))
        var active = model.filters.providers.isEmpty ? all : model.filters.providers
        if on { active.insert(provider) } else { active.remove(provider) }
        model.filters.providers = active == all ? [] : active
        model.drawGeneration += 1
    }

    // MARK: Clusters

    private var clustersSection: some View {
        Section("Topic clusters") {
            if model.clusters.isEmpty {
                Text("No linked groups yet — lower the link threshold.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            ForEach(Array(model.clusters.prefix(30).enumerated()), id: \.offset) { i, cluster in
                Button {
                    model.filters.cluster = model.filters.cluster == i ? -1 : i
                    model.drawGeneration += 1
                } label: {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(Color(nsColor: clusterPalette[clusterColorIndex(cluster.label)]))
                            .frame(width: 9, height: 9)
                        Text(model.clusterDisplayName(i))
                            .lineLimit(1)
                            .help(cluster.label)
                        Spacer()
                        Text("\(cluster.members.count)")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Context pack from this topic…") {
                        model.presentPack(members: cluster.members, label: cluster.label)
                    }
                }
                .listRowBackground(
                    model.filters.cluster == i
                        ? RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.22))
                        : nil
                )
            }
        }
    }

    // MARK: Sources — per-provider freshness

    @ViewBuilder
    private var sourcesSection: some View {
        if !model.conversations.isEmpty {
            Section("Sources — export freshness") {
                ForEach(model.sourceFreshness) { src in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(src.isStale ? Color.orange : Color.green)
                                .frame(width: 7, height: 7)
                            Text(src.provider)
                                .font(.caption)
                            Spacer()
                            Text("\(src.count) chats")
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                        }
                        Text("newest \(fmtDate(src.newest)) — \(staleness(src))")
                            .font(.caption2)
                            .foregroundStyle(src.isStale ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        if let imported = src.lastImport {
                            Text("export imported \(fmtDate(imported))")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        if src.isStale {
                            Text(AppModel.exportInstructions(src.provider))
                                .font(.caption2.italic())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func staleness(_ src: AppModel.SourceFreshness) -> String {
        let d = src.staleDays
        if d <= 30 { return d <= 1 ? "current" : "\(d) days old" }
        if d < 60 { return "\(d) days stale" }
        return "\(d / 30) months stale"
    }

    // MARK: Folder sync

    private var folderSyncSection: some View {
        Section("Folder sync") {
            if model.folderWatcher.watchedURL == nil {
                ConnectFolderButton(model: model)
            } else {
                Button(role: .destructive) {
                    model.folderWatcher.disconnect()
                } label: {
                    Label("Disconnect folder", systemImage: "folder.badge.minus")
                }
            }
            Text(model.folderWatcher.statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Statistics

    private var statisticsSection: some View {
        Section("Statistics") {
            let msgs = model.conversations.reduce(0) { $0 + $1.msgCount }
            let words = model.conversations.reduce(0) { $0 + $1.words }
            statRow("Conversations", model.conversations.count.formatted())
            statRow("Messages", compact(msgs))
            statRow("Words", compact(words))
            statRow("Links", model.edges.count.formatted())
            statRow("Clusters", "\(model.clusters.count)")
            if let span = timeSpan {
                statRow("Span", span)
            }
            if !model.topTerms.isEmpty {
                TopTermsView(terms: model.topTerms) { term in
                    // through the field hook, so the toolbar text matches the panel
                    if let set = model.setSearchField { set(term) } else { model.runSearch(term) }
                }
            }
        }
    }

    private var timeSpan: String? {
        let times = model.conversations.map(\.created).filter { $0 != 0 }
        guard let lo = times.min(), let hi = times.max() else { return nil }
        return "\(fmtDate(lo)) → \(fmtDate(hi))"
    }

    private func statRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit().fontWeight(.medium)
        }
        .font(.callout)
    }

    private func compact(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1e6)
            : n >= 1000 ? String(format: "%.1fk", Double(n) / 1e3)
            : "\(n)"
    }
}

/// The folder-connect affordance, kept separate so fileImporter state stays local.
private struct ConnectFolderButton: View {
    @Bindable var model: AppModel
    @State private var picking = false

    var body: some View {
        Button {
            picking = true
        } label: {
            Label("Connect a folder…", systemImage: "folder.badge.plus")
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                model.folderWatcher.connect(url: url)
            }
        }
    }
}

private struct TopTermsView: View {
    let terms: [String]
    let onTap: (String) -> Void

    var body: some View {
        FlowLayout(spacing: 5) {
            ForEach(terms, id: \.self) { term in
                Button(term) { onTap(term) }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(.quaternary))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
    }
}

/// Tiny activity bars for the lifecycle rows.
struct SparklineView: View {
    let values: [Double]

    var body: some View {
        Canvas { ctx, size in
            guard !values.isEmpty else { return }
            let bw = size.width / CGFloat(values.count)
            for (i, v) in values.enumerated() {
                let h = max(1, CGFloat(v) * size.height)
                let rect = CGRect(x: CGFloat(i) * bw + 0.5, y: size.height - h,
                                  width: max(1, bw - 1), height: h)
                ctx.fill(Path(rect), with: .color(Color(nsColor: NSColor(hexRGB: 0xe0a458)).opacity(v > 0 ? 0.75 : 0.15)))
            }
        }
    }
}

/// Minimal wrapping flow layout for the term chips.
struct FlowLayout: Layout {
    var spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(in: proposal.width ?? 200, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(in: bounds.width, subviews: subviews)
        for (i, origin) in result.origins.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                              proposal: .unspecified)
        }
    }

    private func arrange(in width: CGFloat, subviews: Subviews) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return (origins, CGSize(width: width, height: y + rowHeight))
    }
}
