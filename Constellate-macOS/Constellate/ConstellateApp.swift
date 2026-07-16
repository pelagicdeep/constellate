import SwiftUI
import ConstellateCore

@main
struct ConstellateApp: App {
    @State private var model: AppModel
    @State private var controller = GraphSceneController()

    init() {
        // `Constellate --verify <output-dir>` runs the headless end-to-end check:
        // import the synthetic cowork fixture, link, lay out, snapshot both
        // layouts plus the transition, write a report, exit. Build-pipeline tool.
        let args = CommandLine.arguments
        if let flag = args.firstIndex(of: "--verify"), flag + 1 < args.count {
            let outDir = URL(fileURLWithPath: args[flag + 1])
            let importPath = args.firstIndex(of: "--import-file").flatMap { i -> String? in
                i + 1 < args.count ? args[i + 1] : nil
            }
            VerifyRunner.run(outputDir: outDir, importFile: importPath)
            exit(0)
        }
        // `Constellate --soak <seconds>` runs the headless memory soak: the
        // app's frame loop (apply + renderTick + offscreen render) at ~60/s,
        // printing RSS each second. Env toggles bisect: SOAK_APPLY=0,
        // SOAK_RENDER=0, SOAK_REHEAT=1.
        if let flag = args.firstIndex(of: "--soak"), flag + 1 < args.count {
            VerifyRunner.soak(seconds: Double(args[flag + 1]) ?? 30)
            exit(0)
        }
        if let flag = args.firstIndex(of: "--soak-import"), flag + 1 < args.count {
            VerifyRunner.soakImport(iterations: Int(args[flag + 1]) ?? 20)
            exit(0)
        }
        // `Constellate --stats <file>` prints conversation/edge/cluster stats
        // for any import file; `--render <file> <out.png>` renders the settled
        // galaxy offscreen at full scale to judge layout structure headlessly.
        if let flag = args.firstIndex(of: "--stats"), flag + 1 < args.count {
            VerifyRunner.stats(path: args[flag + 1])
            exit(0)
        }
        // `Constellate --evaluate <db-copy-path>`: engine head-to-head +
        // insights findings on a real corpus, headless, printing a report.
        // `Constellate --warm <db>`: pre-compute the embedding cache for a
        // store so the app's first semantic run is instant.
        if let flag = args.firstIndex(of: "--warm"), flag + 1 < args.count {
            VerifyRunner.warm(dbPath: args[flag + 1])
            exit(0)
        }
        if let flag = args.firstIndex(of: "--insights"), flag + 1 < args.count {
            VerifyRunner.insights(dbPath: args[flag + 1])
            exit(0)
        }
        // `Constellate --search <db> <query…>`: blended search against a real
        // store with per-stage latency. `--pack <db>`: context pack from the
        // top recurrence group at every budget.
        if let flag = args.firstIndex(of: "--search"), flag + 2 < args.count {
            VerifyRunner.search(dbPath: args[flag + 1],
                                query: args[(flag + 2)...].joined(separator: " "))
            exit(0)
        }
        if let flag = args.firstIndex(of: "--pack"), flag + 1 < args.count {
            VerifyRunner.pack(dbPath: args[flag + 1])
            exit(0)
        }
        // `--profile <db>`: the persistent About-me extraction, full block +
        // honest counts. `--lifecycles <db>`: topic burst/drift report.
        // `--duplicates <db>`: dry-run of the dedup pass.
        if let flag = args.firstIndex(of: "--profile"), flag + 1 < args.count {
            VerifyRunner.profile(dbPath: args[flag + 1])
            exit(0)
        }
        if let flag = args.firstIndex(of: "--lifecycles"), flag + 1 < args.count {
            VerifyRunner.lifecycles(dbPath: args[flag + 1])
            exit(0)
        }
        if let flag = args.firstIndex(of: "--purge-dateless"), flag + 1 < args.count {
            VerifyRunner.purgeDateless(dbPath: args[flag + 1])
            exit(0)
        }
        if let flag = args.firstIndex(of: "--sources"), flag + 1 < args.count {
            VerifyRunner.sources(dbPath: args[flag + 1])
            exit(0)
        }
        if let flag = args.firstIndex(of: "--duplicates"), flag + 1 < args.count {
            VerifyRunner.duplicates(dbPath: args[flag + 1])
            exit(0)
        }
        if let flag = args.firstIndex(of: "--ask"), flag + 2 < args.count {
            VerifyRunner.ask(dbPath: args[flag + 1],
                             question: args[(flag + 2)...].joined(separator: " "))
            exit(0)
        }
        if let flag = args.firstIndex(of: "--explain-gaps"), flag + 1 < args.count {
            VerifyRunner.explainGaps(dbPath: args[flag + 1])
            exit(0)
        }
        // `--stress-render [n]`: concurrent render-thread stress (see
        // VerifyRunner.stressRender); run under TSan for the race proof.
        if let flag = args.firstIndex(of: "--stress-render") {
            let n = flag + 1 < args.count ? Int(args[flag + 1]) ?? 3000 : 3000
            VerifyRunner.stressRender(iterations: n)
            exit(0)
        }
        if let flag = args.firstIndex(of: "--evaluate"), flag + 1 < args.count {
            VerifyRunner.evaluate(dbPath: args[flag + 1])
            exit(0)
        }
        if let flag = args.firstIndex(of: "--render"), flag + 2 < args.count {
            VerifyRunner.renderGalaxy(path: args[flag + 1], out: URL(fileURLWithPath: args[flag + 2]))
            exit(0)
        }
        _model = State(initialValue: AppModel())
        if Bundle.main.bundleIdentifier == nil {
            // dev-harness binary (swift run): promote to a regular windowed app
            DispatchQueue.main.async {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    var body: some Scene {
        Window("Constellate", id: "main") {
            ContentView(model: model, controller: controller)
                .frame(minWidth: 940, minHeight: 620)
                .task { await model.boot() }
                .preferredColorScheme(nil)      // both appearances; dark is the design target
        }
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(after: .sidebar) {
                Button("Galaxy layout") { model.layoutMode = .galaxy }
                    .keyboardShortcut("1", modifiers: .command)
                Button("Axes layout") { model.layoutMode = .axes }
                    .keyboardShortcut("2", modifiers: .command)
                Divider()
                Button("Fit view") { controller.fitView() }
                    .keyboardShortcut("0", modifiers: .command)
            }
        }
    }
}
