# Constellate for macOS

Native SwiftUI + SceneKit port of the Constellate web app (`../index.html`, the
executable specification). Same importers, same TF-IDF linking, same PCA topic
axes, same snapshot format — conversation IDs stay `provider:nativeId`, so
snapshot files interoperate with the web app in both directions.

## Layout

```
Constellate-macOS/
├── Constellate.xcodeproj/        canonical build: sandboxed .app + test action
├── Constellate/                  app target sources (SwiftUI, SceneKit, FSEvents)
├── ConstellateKit/               local Swift package
│   ├── Sources/ConstellateCore/  parsers, zip, linker, PCA, layouts, SQLite store
│   └── Tests/ConstellateCoreTests/  fixtures + parity tests vs the web reference
└── Package.swift                 dev harness: builds the app with plain `swift build`
```

## Building

**With Xcode 15+** — open `Constellate.xcodeproj`, or:

```sh
xcodebuild -project Constellate.xcodeproj -scheme Constellate build   # app
xcodebuild -project Constellate.xcodeproj -scheme Constellate test    # unit tests
```

The shared scheme's test action runs `ConstellateCoreTests` from the package.
Verified with Xcode 26 on macOS 26: clean build with zero warnings, all 151
tests pass.

**Without Xcode** (Command Line Tools only — how this project was originally
developed and verified):

```sh
cd ConstellateKit && swift test        # 151 unit tests
cd .. && swift build -c release        # unbundled dev binary
./.build/release/Constellate           # run the app
./.build/release/Constellate --verify /tmp/out \
    --import-file "ConstellateKit/Tests/ConstellateCoreTests/Fixtures/cowork-synthetic.json"   # headless end-to-end check (synthetic fixture)
```

`--verify` imports the synthetic cowork fixture, asserts 12 conversations, renders offscreen
snapshots of the galaxy layout, the animated transition, and the axes layout,
checks control directions (orbit/pan/zoom must follow the drag like the web),
exercises folder watching + snapshot write-back (and that the app's own docs
are ignored, not imported), benchmarks a 10,000-node universe, and writes
`report.json`. Two memory soaks exist for leak hunting: `--soak <seconds>`
runs the frame loop headlessly printing RSS once per second (env bisection:
`SOAK_APPLY=0`, `SOAK_RENDER=0`, `SOAK_REHEAT=1`, `SOAK_REBUILD=1`), and
`--soak-import <n>` repeats the full import cycle. Further headless tools:
`--stats <file|folder|zip>` (corpus/link/cluster stats through the real import walker — provider archives work directly), `--render <file> <out.png>`
(settled galaxy at full scale), `--warm <db>` (pre-compute the embedding
cache), `--evaluate <db>` (engine head-to-head + calibration sweeps),
`--insights <db>` (structural gaps + recurring questions, full titles),
`--search <db> <query…>` (the blended search path with per-stage latency and
the ranked top ten), `--pack <db>` (context pack from the top recurrence
group at every budget, Brief pack printed verbatim), `--profile <db>`
(the About-me extraction with honest accept/reject counts and the full
paste block), `--lifecycles <db>` (topic burst/drift report),
`--duplicates <db>` (dedup dry run), `--ask <db> <question…>` and
`--explain-gaps <db>` (the on-device model paths, or their exact
availability reason when Apple Intelligence is off), and `--ui-probe`
(launch arg: steps view settings on a timer so the live window can be
screencaptured for verification).

## Controls

- **Drop export files anywhere on the window** to import them (same types as
  the Import button, with a highlighted drop target)
- **Drag** orbits · **shift-/⌘-/right-drag** pans · **scroll or trackpad pinch** zooms
- **Two-finger double-tap** (smart zoom) fits the whole graph, same as **⌘0**
- **Click** a star to open it in the inspector · **hover** highlights its neighbors
- **⌘-click** stars to multi-select (a chip offers a context pack of the set);
  **Escape** unwinds multi-select → selection → search
- **/** focuses search (macOS 15+). Search is FTS5 over every message blended
  with semantic ranking of the conversation embeddings: `"quoted phrases"`,
  `prefix*`, and `AND` / `OR` / `NOT` all work, plain words prefix-match as
  you type, and conceptually relevant chats surface with a "meaning" badge
  even when they share no vocabulary with the query. The results panel shows
  provider, date, highlighted snippet, per-engine scores, and the measured
  latency; exact matches are never buried under fuzzy ones
- **⌘1 / ⌘2** switch between the galaxy and axes layouts
- **Drag across the timeline** brushes a date range; a short drag or double-click clears it

**Context packs** turn a set of conversations into one compact chronological
markdown primer for pasting into a fresh LLM chat: your own questions and
constraints kept, pleasantries and attachment markers dropped, assistant text
reduced to one boilerplate-stripped outcome per chat, near-duplicates
collapsed via embeddings, hard-capped to a chosen budget (~4k / ~16k / ~64k
chars) with exact char/token counts shown. Build one from a search result
set, a topic cluster (context menu), a recurring question (context menu or
the button in the expanded row), a ⌘-click multi-selection, or the Export
menu — then Copy to clipboard or save as markdown.

Sidebar settings (all persisted in the local store across relaunches):

- **View** — color scheme (provider / cluster / age / word count; continuous
  schemes get an editable two-anchor ramp interpolated in OKLab), a Show
  links toggle, edge brightness and width, node brightness and size, star
  glow (an HDR bloom pass; 0 disables), and invert toggles for horizontal /
  vertical orbit drag (default is the web's grab-the-globe feel)
- **Links** — an engine picker (Lexical TF-IDF · Semantic on-device
  embeddings · Blended, the default, chosen by head-to-head evaluation), a
  significance slider (disparity-filter backbone: keep links stronger than
  chance for that conversation; raw threshold remains as Advanced),
  Strict / Balanced / Loose presets, live readouts, and a weakest-link
  preview with the shared terms — or "linked by meaning" when the semantic
  engine connects chats with no common vocabulary. Semantic vectors come
  from NLEmbedding.sentenceEmbedding (ships with macOS, strictly offline —
  that API has no download surface), chunk-embedded, length-weighted,
  L2-normalized, cached in SQLite by content hash
- **Insights** — blind spots (community pairs with high centroid
  similarity but far fewer inter-links than the configuration-model
  expectation, each with its best unlinked bridge pair, drawn as a dashed
  line with both communities highlighted) and recurring questions
  (near-duplicate opening prompts at raw cosine ≥ 0.94, ranked by count ×
  time span, with providers and date range)
- **Axes** — X, Y, Z each independently mapped to time, topic axis 1/2, word
  count (log), message count, or provider lanes; axis end labels and the
  legend follow the mapping
- **Providers** — per-provider node colors via standard color wells

## Importing

Archives are memory-mapped and only the entries worth parsing are ever
inflated — OpenAI's current split export (conversations-000.json …
conversations-005.json among hundreds of attachment blobs) reads its ~10 MB
of JSON out of a 382 MB zip at ~30 MB peak instead of 430+ MB. Every import
failure surfaces as a dismissable error naming the file and the reason
(never a silent no-op), long imports show per-file progress, and the folder
watcher marks a file as done only after its import actually produced
conversations — failures are retried on the next scan and relaunch.

## On-device intelligence

With Apple Intelligence enabled (macOS 26), the app uses the system's
FoundationModels — fully on-device, nothing leaves the Mac, and this app
never triggers a model download — for grounded answers over search results
(with clickable citations), human topic names, one-line conversation
summaries, and one-sentence explanations of structural gaps. Every feature
degrades gracefully when the model is unavailable and says why in the
sidebar; CLT-only builds compile the whole layer out via `canImport`.

Always-on (no model needed): the **About me profile** — conservative
statistical extraction of first-person facts from your own messages
(questions, hypotheticals, imperatives, quoted text and code are rejected;
contradictions resolve by recency with the superseded fact kept visible;
edits/deletions/pins survive every rebuild), rendered as a paste-ready
block. **Topic lifecycles** — Kleinberg burst detection, alive/dormant/dead
status, and semantic drift with entered/left terms per topic. **Duplicate
merge** — exact and near-duplicate imports collapse to the fullest copy,
reversibly. **Hide** works from the inspector, multi-select and search;
everything hidden is restorable from the Export menu and stays hidden
across re-imports. Conversations are indexed into **system Spotlight**
(⌘Space deep-links back to the star), and the timeline has a **time-lapse**
play button that replays the archive chronologically.

## Storage

SQLite via the system `libsqlite3` (`ConversationStore`), one row per
conversation with messages as a JSON column, plus a `kv` table for the watched
folder's security-scoped bookmark and seen-file mtimes. Chosen over SwiftData
(v1 on macOS 14, no control over schema or file location) and GRDB (allowed but
unnecessary — the app's only access patterns are load-all at launch and
bulk-upsert after import). Originals are never re-parsed on launch.

## Faithfulness to the web reference

The pure engine (`ConstellateCore`) is tested against ground truth generated by
running the actual PURE section of `index.html` under Node: hashId, toMs,
tokenizer, TF-IDF edge weights, cluster labels, PCA coordinates and pole terms,
and the demo-universe RNG stream all match exactly (see
`Tests/ConstellateCoreTests/Fixtures/reference.json`). JS quirks are ported
deliberately: `Map` insertion-order iteration, stable sorts, `||`-falsy
timestamp backfill, UTF-16 string slicing, ToInt32 LCG wraparound, and the
re-evaluated loop bound in the demo generator.

Clustering is Louvain-style community detection (greedy modularity label
moves), identical in the web PURE section and the Swift port — connected
components collapsed 84% of a real 1,129-chat Gemini import into one blob.
The Gemini parser drops Takeout attachment-metadata subtitles ("Attached 1
file.", bare filenames) that previously injected png/screenshot vocabulary
into TF-IDF, and the tokenizer stopword list includes file-noise tokens.
Both changes live in `index.html` first; `reference.json` was regenerated
from the updated reference.

Native-only layout extras (the web keeps its own simpler sim): galaxy members
seed near their Louvain community, feel a weak centroid pull, and cross-
community springs are damped so communities settle into distinct
constellations at 1,000+ nodes instead of one ball.

Known deviations, all cosmetic or unreachable in practice:

- At thousands of nodes, exactly tied candidate scores can pick different
  (interchangeable) partners than the web build, because V8's Math.log and
  Apple's libm differ by an ULP on some inputs; fixture parity is exact.

- ChatGPT mapping-tree fallback (only when `current_node` is missing/invalid):
  ties on identical `create_time` break by node key instead of file order,
  because `JSONSerialization` does not preserve object key order.
- Point/edge rendering uses SceneKit `SCNProgram` Metal shaders instead of
  Three.js; the size/falloff/dimming math is transcribed 1:1. The single
  source of truth is `GraphShaders.metal`: Xcode builds compile it into the
  app's `default.metallib`, while the CLT-only SPM harness (no Metal
  toolchain) ships it as a bundle resource and compiles it at runtime. A
  shader failure logs loudly (os_log + status message) and edges degrade to
  plain line-primitive rendering rather than vanishing. Two hard-won
  rendering rules: the SCNView must be opaque (over a transparent layer the
  compositor multiplies by destination alpha and silently erases additive
  edges and bloom), and point sizes / edge widths must be scaled by the
  backing factor (Metal works in device pixels; a Retina drawable otherwise
  renders everything at half size).
- Labels are a `CATextLayer` pool over the SCNView rather than DOM elements.
