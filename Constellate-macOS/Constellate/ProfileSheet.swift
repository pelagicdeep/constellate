import SwiftUI
import ConstellateCore

/// "About me" — review and curate the extracted profile, then copy the
/// paste-ready block. Every fact is editable, deletable, pinnable, and cites
/// its source conversation; superseded facts stay visible, struck through.
struct ProfileSheet: View {
    @Bindable var model: AppModel
    let controller: GraphSceneController
    @State private var budgetIndex = 1
    @State private var editingId: String? = nil
    @State private var editText = ""
    @State private var showSuperseded = true
    @State private var newFactText = ""
    @State private var newFactCategory: ProfileCategory = .identity

    private var markdown: String {
        profileMarkdown(model.profile, budget: AppModel.profileBudgets[budgetIndex],
                        now: Date().timeIntervalSince1970 * 1000)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("About me").font(.headline)
                Spacer()
                let inBlock = model.profile.facts.filter(\.inPasteBlock).count
                let review = model.profile.facts.filter(\.needsReview).count
                let quarantined = model.profile.facts.filter { $0.isQuarantined && !$0.deleted }.count
                Text("\(inBlock) in block · \(review) need review\(quarantined > 0 ? " · \(quarantined) flagged" : "")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("Facts you've stated about yourself, trusted by corroboration: only facts stated in several conversations (or ones you trust explicitly) enter the paste block. Confirm admits a once-stated fact to the block, but a newer contradicting statement can still supersede it. Pin makes a fact authoritative — nothing ever overrides it. Facts you add yourself are exempt from quarantine and supersession entirely. Every choice survives rebuilds and imports.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Picker("Size", selection: $budgetIndex) {
                    Text("Compact ~1k").tag(0)
                    Text("Standard ~2.5k").tag(1)
                    Text("Full ~6k").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 300)
                Text("\(markdown.count.formatted()) chars ≈ \((markdown.count / 4).formatted()) tokens")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle("Show superseded", isOn: $showSuperseded)
                    .font(.caption)
                    .toggleStyle(.checkbox)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    // corroborated / user-trusted: what actually gets pasted
                    ForEach(ProfileCategory.allCases, id: \.self) { cat in
                        let facts = model.profile.facts.filter {
                            $0.category == cat && !$0.deleted && !$0.isQuarantined && !$0.needsReview
                                && (showSuperseded || $0.supersededBy == nil)
                        }
                        if !facts.isEmpty {
                            Text(cat.label)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(facts) { fact in
                                factRow(fact)
                            }
                        }
                    }
                    // single-source: kept out of the paste block until confirmed
                    let review = model.profile.facts.filter(\.needsReview)
                    if !review.isEmpty {
                        Divider()
                        Text("Needs review — stated only once")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text("One conversation isn't corroboration. Confirm what's really you; it joins the paste block. Delete what isn't.")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        ForEach(review) { fact in
                            factRow(fact)
                        }
                    }
                    // quarantined: persona/proxy or consensus conflict
                    let flagged = model.profile.facts.filter { $0.isQuarantined && !$0.deleted }
                    if !flagged.isEmpty {
                        Divider()
                        Text("Probably not you")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)
                        ForEach(flagged) { fact in
                            factRow(fact)
                        }
                    }
                    if model.profile.facts.filter({ !$0.deleted }).isEmpty {
                        Text("No facts extracted yet — the profile builds automatically after import.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(2)
            }
            .frame(height: 340)

            // user-authored facts: unconditionally in the block, exempt from
            // quarantine and supersession. "I was born on May 5, 2007."
            // settles every age question permanently.
            HStack(spacing: 8) {
                TextField("Add a fact in your own words…", text: $newFactText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addFact() }
                Picker("", selection: $newFactCategory) {
                    ForEach(ProfileCategory.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .frame(width: 170)
                Button("Add fact") { addFact() }
                    .disabled(newFactText.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            HStack {
                Button("Copy About me") {
                    model.copyProfile(budget: AppModel.profileBudgets[budgetIndex])
                    model.profilePresented = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.profile.facts.filter(\.isActive).isEmpty)
                Spacer()
                Button("Done") { model.profilePresented = false }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 640)
    }

    @ViewBuilder
    private func factRow(_ fact: ProfileFact) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if editingId == fact.id {
                TextField("Fact", text: $editText, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout)
                    .onSubmit { commitEdit(fact) }
                Button("Save") { commitEdit(fact) }
                    .controlSize(.small)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(fact.displayText)
                        .font(.callout)
                        .strikethrough(fact.supersededBy != nil)
                        .foregroundStyle(fact.supersededBy != nil ? .secondary : .primary)
                    HStack(spacing: 6) {
                        // corroboration is WHY the profile trusts what it trusts
                        if fact.authored {
                            Label("added by you", systemImage: "person.fill.checkmark")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.green)
                        } else {
                            Text("\(fact.sources.count) conv\(fact.sources.count == 1 ? "" : "s") · \(fact.monthCount) mo")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(fact.sources.count >= 2 ? Color.green : Color.orange)
                        }
                        // supersession protection at a glance
                        if fact.pinned || fact.authored {
                            Label("locked", systemImage: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .help(fact.authored ? "Written by you — exempt from quarantine and supersession"
                                                    : "Pinned — immune to supersession")
                        } else if !fact.deleted {
                            Label("can be superseded", systemImage: "lock.open")
                                .font(.caption2)
                                .foregroundStyle(.quaternary)
                                .help("A newer contradicting statement would replace this fact (kept visible, marked superseded)")
                        }
                        if fact.confirmed && fact.sources.count < 2 && !fact.authored {
                            Text("confirmed by you")
                                .font(.caption2)
                                .foregroundStyle(.green)
                        }
                        if fact.supersededBy != nil {
                            Text("superseded by a newer statement")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Button {
                            if let i = model.factSourceIndex(fact) {
                                model.profilePresented = false
                                model.select(i)
                                controller.focus(on: i, zoom: true)
                            }
                        } label: {
                            Text("source · \(fmtDate(fact.sourceTs))")
                                .font(.caption2)
                                .underline()
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tertiary)
                    }
                    if let why = fact.quarantineReason, !fact.released {
                        Text(why)
                            .font(.caption2.italic())
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let stale = staleMonotoneNote(fact, profile: model.profile,
                                                     now: Date().timeIntervalSince1970 * 1000) {
                        Text(stale)
                            .font(.caption2.italic())
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                HStack(alignment: .top, spacing: 7) {
                    if fact.isQuarantined {
                        Button("Release") { model.releaseProfileFact(id: fact.id) }
                            .font(.caption2)
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .help("This IS me — unflag it")
                    } else if fact.needsReview {
                        captioned("confirm", "checkmark.circle",
                                  help: "Adds this once-stated fact to the paste block; a newer contradicting statement can still supersede it") {
                            model.confirmProfileFact(id: fact.id)
                        }
                    }
                    captioned(fact.pinned ? "pinned" : "pin", fact.pinned ? "pin.fill" : "pin",
                              help: "Authoritative — immune to supersession; nothing ever overrides a pinned fact") {
                        model.pinProfileFact(id: fact.id)
                    }
                    captioned("edit", "pencil",
                              help: "Rewrite this fact; your wording survives every rebuild") {
                        editingId = fact.id
                        editText = fact.displayText
                    }
                    if !fact.authored {
                        captioned("not me", "person.crop.circle.badge.xmark",
                                  help: "Permanently exclude this fact's whole source conversation from the profile") {
                            model.excludeConversationFromProfile(fact.sourceConvId)
                        }
                    }
                    captioned("delete", "trash",
                              help: "Remove — never re-extracted, even from future imports") {
                        model.deleteProfileFact(id: fact.id)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.35)))
    }

    /// Icon + permanent short caption: the trust actions differ in ways a
    /// hover tooltip can't teach.
    private func captioned(_ caption: String, _ systemImage: String, help: String,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Image(systemName: systemImage)
                Text(caption)
                    .font(.system(size: 8))
            }
        }
        .help(help)
    }

    private func commitEdit(_ fact: ProfileFact) {
        model.editProfileFact(id: fact.id, text: editText)
        editingId = nil
    }

    private func addFact() {
        let text = newFactText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        model.addAuthoredFact(text: text, category: newFactCategory)
        newFactText = ""
    }
}
