import SwiftUI
import UniformTypeIdentifiers
import ConstellateCore

/// Generate a context pack from the pending selection: pick a size budget,
/// see the exact character/token cost, then copy it (the primary use — paste
/// into a fresh LLM chat) or save it as markdown.
struct ContextPackSheet: View {
    @Bindable var model: AppModel
    @State private var budgetIndex = 1
    @State private var pack: ContextPack?
    @State private var building = false
    @State private var exporting = false
    @State private var doc: DataDocument?

    private let budgetLabels = ["Brief ~4k", "Standard ~16k", "Deep ~64k"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Context pack — \(model.packLabel.isEmpty ? "selection" : model.packLabel)")
                .font(.headline)
                .lineLimit(1)
            Text("A compressed, chronological primer built from \(model.packMembers.count) conversation\(model.packMembers.count == 1 ? "" : "s"): your own questions and constraints, one outcome per chat, duplicates collapsed. Paste it into a new chat so the model starts with your history.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Picker("Size", selection: $budgetIndex) {
                ForEach(0..<3) { i in Text(budgetLabels[i]).tag(i) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            HStack(spacing: 10) {
                if building {
                    ProgressView().controlSize(.small)
                    Text("Distilling…").font(.caption).foregroundStyle(.secondary)
                } else if let pack {
                    Text("\(pack.chars.formatted()) chars ≈ \(pack.approxTokens.formatted()) tokens")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                    if pack.droppedDuplicates > 0 {
                        Text("\(pack.droppedDuplicates) duplicate\(pack.droppedDuplicates == 1 ? "" : "s") collapsed")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if pack.firstTs > 0 {
                        Text("\(fmtDate(pack.firstTs))–\(fmtDate(pack.lastTs))")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer()
            }

            ScrollView {
                Text(pack?.markdown ?? "")
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(height: 280)
            .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.4)))

            HStack {
                Button("Copy to clipboard") {
                    guard let pack else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(pack.markdown, forType: .string)
                    model.statusMessage = "Context pack copied — \(pack.chars.formatted()) chars ≈ \(pack.approxTokens.formatted()) tokens."
                    model.packPresented = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(pack == nil)
                Button("Save as markdown…") {
                    guard let pack else { return }
                    doc = DataDocument(data: Data(pack.markdown.utf8), type: .plainText)
                    exporting = true
                }
                .disabled(pack == nil)
                Spacer()
                Button("Done") { model.packPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 580)
        .task(id: budgetIndex) { await regenerate() }
        .fileExporter(isPresented: $exporting,
                      document: doc,
                      contentType: UTType(filenameExtension: "md") ?? .plainText,
                      defaultFilename: "context-pack") { result in
            doc = nil
            if case .success(let url) = result {
                model.statusMessage = "Context pack saved to \(url.lastPathComponent)."
            }
        }
    }

    private func regenerate() async {
        building = true
        pack = await model.buildPack(budget: contextPackBudgets[budgetIndex])
        building = false
    }
}
