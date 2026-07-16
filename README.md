# Constellate

Your entire LLM chat history — every provider, every model — as one explorable
3D node map. Conversations that talk about the same things pull together, so
proximity means similarity; a second layout puts time on one axis and your two
strongest topic contrasts on the others.

Constellate ships as **two independent apps that share one engine and one file
format**:

- **A zero-build web app** — a single `index.html` plus a locally vendored copy
  of Three.js. Open it in a browser; nothing to install.
- **A native macOS app** — SwiftUI + SceneKit/Metal, built from source. Same
  importers, same TF-IDF linking, same PCA topic axes.

Conversation IDs are `provider:nativeId` in both, so a snapshot exported from
one imports into the other.

> **Everything runs on your machine.** No servers, no accounts, no uploads, no
> telemetry, no network requests of any kind. Parsing, similarity linking, PCA,
> on-device embeddings, and rendering all happen locally. Your chat history
> never leaves the device. This is the whole point of the project — see
> [How it works](#how-it-works).

This repository contains **no personal data**. The apps start empty and you
supply your own provider exports; the only bundled conversations are a small
synthetic demo dataset and synthetic test fixtures (invented topics, no real
people).

---

## The web app

A single self-contained HTML file. No build step, no dependencies to install —
Three.js is vendored in `vendor/three.min.js` and loaded from disk.

### Requirements

- **Any modern browser** for importing and exploring (Chrome, Edge, Safari
  16.4+, Firefox).
- **Chrome or Edge** specifically for the optional *folder sync* feature, which
  uses the File System Access API (`showDirectoryPicker`) that only Chromium
  browsers implement.

### Run it

```sh
# from the repo root — just open the file
open index.html            # macOS
# or double-click index.html, or drag it into a browser tab
```

No local server is required; it runs straight from the `file://` URL.

### First open — the demo universe

On first open the app is empty and shows a welcome panel. Click **“Load demo
universe”** to populate a small, procedurally generated synthetic dataset (about
150 invented conversations across several providers) so you can explore the
galaxy layout, the axes layout, search, and clustering without any of your own
data. The demo is generated in-browser and contains no real conversations.

### Load your own data

Drag any of these **onto the window** to import them:

- a **ChatGPT** export `.zip` (dropped whole — the app reads only the
  conversation JSON out of the archive),
- a **Claude** export `.zip`,
- a **Gemini** Takeout `MyActivity.json`,
- **markdown** files or folders (with optional `provider:` frontmatter),
- a Constellate **snapshot** JSON.

See [Getting your exports](#getting-your-provider-exports) for how to request
each one. Re-imports are safe: conversations dedupe by ID and the newer copy
wins.

### Folder sync (Chrome/Edge)

Sidebar → **Folder sync → Connect a folder**. Constellate then watches that
folder: any export dropped in imports automatically (at launch and once a
minute), and a `constellate-snapshot.json` backup is written back after every
import. Point it at the folder where your export `.zip`s land and the map keeps
itself current.

### Data & privacy in the browser

Imported conversations are cached in this browser’s **IndexedDB** and nowhere
else. **Export ▾ → Erase all local data** removes that copy completely; your
original export files are untouched.

---

## The native macOS app

A native SwiftUI app (three-pane layout, unified toolbar, SF Symbols) with the
3D graph rendered through SceneKit + Metal. It is functionally a superset of the
web app and adds on-device AI features when the hardware supports them.

There is **no signed, downloadable release** — you build it from source. (A
signed build a stranger could double-click would require an Apple Developer
account and notarization, which is out of scope for this project.)

### Hard requirements

- **Apple silicon** Mac (M-series).
- **macOS 26** and **Xcode 26** (with the Command Line Tools) to build. This is
  the configuration the project is developed and verified on.
- The **on-device AI features** (grounded answers over search results with
  citations, human topic names, one-line summaries, gap explanations)
  additionally require **Apple Intelligence** to be enabled in **System
  Settings → Apple Intelligence & Siri**. When it is off or unavailable, those
  features **degrade gracefully** — the app still imports, links, lays out,
  searches, and renders; each AI feature simply says why it is unavailable in
  the sidebar. Command-Line-Tools-only builds compile the AI layer out entirely.

Everything that is *not* AI — import, TF-IDF linking, PCA axes, semantic search
via the system embedding model, clustering, the profile extractor, Spotlight
indexing — works on any supported Mac with no Apple Intelligence.

### Build from source

The project builds two ways. Both are exactly how it is built today.

**Command Line Tools only** (no Xcode UI needed — how it was originally
developed):

```sh
cd Constellate-macOS

# run the 151-test unit suite (pure engine, no Metal toolchain needed)
cd ConstellateKit && swift test
cd ..

# build and run the app itself
swift build -c release
./.build/release/Constellate
```

**With Xcode:**

```sh
cd Constellate-macOS
open Constellate.xcodeproj          # then ⌘R to run, ⌘U to test
# …or headlessly:
xcodebuild -project Constellate.xcodeproj -scheme Constellate build
xcodebuild -project Constellate.xcodeproj -scheme Constellate -destination 'platform=macOS' test
```

See [`Constellate-macOS/README.md`](Constellate-macOS/README.md) for the full
architecture, the headless `--verify`/`--stats`/`--search`/… developer tools,
and the notes on faithfulness to the web reference.

### Getting past Gatekeeper

Because you built it yourself, the app is **unsigned** (or ad-hoc signed).
macOS Gatekeeper will refuse to open it on the first try. To allow it:

- **Right-click** the app (or the built binary) → **Open**, then confirm in the
  dialog; **or**
- open **System Settings → Privacy & Security**, scroll to the blocked-app
  notice, and click **Open Anyway**; **or**
- for the CLT binary, clear the quarantine attribute if present:
  `xattr -dr com.apple.quarantine ./.build/release/Constellate`.

This is expected for any locally built, unsigned macOS app.

### First-run setup

1. Launch the app. It opens empty.
2. **Connect a watched folder** (toolbar / sidebar) — pick the folder where your
   provider exports will land. The app remembers it across launches via a
   security-scoped bookmark, re-imports anything new or changed, and writes a
   `constellate-snapshot.json` backup there after each import.
3. **Drop your exports** into that folder (or use the Import button). Request
   them from each provider as described below.

---

## Getting your provider exports

Providers only hand a chat archive to the logged-in account holder, so this step
is yours to do once per provider. Drop whatever you receive into the watched
folder (web app: onto the window).

| Provider | How to request it | What you get |
|---|---|---|
| **ChatGPT** | chatgpt.com → **Settings → Data Controls → Export data** | A `.zip` emailed to you — drop the whole zip in |
| **Claude** | claude.ai → **Settings → Privacy → Export data** | A `.zip` link emailed to you — drop the whole zip in |
| **Gemini** | [takeout.google.com](https://takeout.google.com) → Deselect all → **My Activity** → filter to **Gemini Apps** → format **JSON** → Export | A `MyActivity.json` — drop it in |
| **Grok / DeepSeek / Perplexity / Mistral / local models** | Export or capture as markdown where offered | `.md` files/folders — `provider:` frontmatter sets the node color |

Google exports prompts (sometimes with reply summaries), not full replies —
that is a Takeout limitation, not the app’s.

---

## How it works

The selling point is that all of this is **local and offline**:

- **Import** parses each provider format into one unified schema. Archives are
  memory-mapped and only the conversation JSON is inflated (a 380 MB ChatGPT zip
  reads its ~10 MB of JSON without unpacking the attachment blobs).
- **Linking** is TF-IDF cosine similarity between conversations, computed in the
  browser / on the Mac. Same-topic chats — even across different providers —
  connect; a disparity-filter backbone keeps only links stronger than chance.
- **Topic axes** are the top two principal components (PCA, power iteration) of
  those TF-IDF vectors, with the dominant terms at each pole shown as axis
  labels. Recomputed from *your* corpus on every import.
- **Clustering** is Louvain-style community detection over the link graph, each
  community named by its dominant terms.
- **Semantic search** (native app) blends full-text search with the system’s
  on-device sentence embeddings (`NLEmbedding.sentenceEmbedding`, which ships
  with macOS and has no network surface). Conceptually related chats surface
  even when they share no vocabulary with the query.
- **On-device AI** (native app, when Apple Intelligence is enabled) uses Apple’s
  `FoundationModels` — fully on-device — for grounded, cited answers over search
  results, human-readable topic names, one-line summaries, and gap explanations.
  The app never triggers a model download and never makes a network request.

No analytics, no telemetry, no cloud embedding APIs, no accounts. The only
persistence is a local IndexedDB (web) or a local SQLite file (native) plus the
snapshot files you choose to keep.

### Universal snapshot schema

Both apps read and write the same portable JSON:

```json
{ "conversations": [ { "id": "provider:xyz", "title": "…", "provider": "chatgpt",
  "model": "gpt-4o", "created": "2025-01-01T00:00:00Z",
  "messages": [ { "role": "user", "text": "…", "ts": "…" } ] } ] }
```

---

## Repository layout

```
index.html                     the entire web app (PURE engine + 3D renderer)
vendor/three.min.js            vendored Three.js r128 (MIT; license header inline)
Constellate-macOS/             the native SwiftUI app
  Constellate/                 app target (SwiftUI, SceneKit, Metal, FSEvents)
  ConstellateKit/              Swift package: parsers, linker, PCA, store, tests
  README.md                    native-app architecture & developer tooling
CLAUDE-CODE-PROMPT.txt         the prompt used to build the native port
LICENSE                        MIT
```

The web app’s parsing/linking/PCA engine (the `PURE-START … PURE-END` section of
`index.html`) is the executable specification; the Swift port is tested against
ground truth generated by running that exact section under Node. Both operate on
the same synthetic fixtures — there is no real chat data anywhere in this repo.

---

## License

MIT — see [LICENSE](LICENSE), Copyright © 2026 Carter Johnson. Vendored Three.js
is MIT (Copyright © 2010–2021 Three.js Authors); its license header is retained
in `vendor/three.min.js`.
