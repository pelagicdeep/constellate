# Mapping Your Entire LLM Chat History as a "Mini-Universe": Tools, Pipelines, and What Actually Works

## TL;DR
- **No single turnkey product** takes your entire multi-provider chat history (ChatGPT + Claude + Gemini + local) and renders it as one interconnected cross-conversation node "universe." The category is genuinely nascent as of mid-2026 — most tools that advertise "graph" only visualize branching *within a single conversation*.
- **The best realistic path is a pipeline you assemble:** export each provider's data → convert to Obsidian markdown with the **Nexus AI Chat Importer** plugin (ChatGPT, Claude, Mistral, Perplexity) → explore in **Obsidian's native graph view**. For a true "point-cloud galaxy" of thousands of chats, layer on an **embeddings → Nomic Atlas** map. For ongoing live capture, add a self-hosted proxy (LibreChat/OpenWebUI) or an auto-capturing browser extension (Chat Vault).
- Watch the distinction throughout: **cross-conversation corpus graph** (what you want) vs. **single-conversation branch tree** (what most "graph" extensions actually deliver) vs. **concept/word network** (InfraNodus) vs. **unified searchable archive** (which you said is not enough on its own).

## Key Findings

1. **The "graph" you'll find most often is the wrong graph.** A large cluster of browser extensions — ChatTree, KnowTree's Conversation Graph, Tangent View, ChatMind Visualizer, Claude Branch Viewer, ChatGPT Conversation Tree Graph Visualizer — render nodes and edges, but each node is a *message* and each edge is an *edit/regeneration branch within one chat*. These do not connect separate conversations into a corpus map. They are excellent for navigating one long branched chat; they are not a "mini-universe" of everything.

2. **Obsidian is the most practical destination for a true cross-conversation graph.** Obsidian's graph view renders one node per note and edges per `[[wikilink]]`. If you import each conversation as its own note (and tag/link them), you get a browsable universe of your whole corpus. The importer of choice is **Nexus AI Chat Importer** (multi-provider: ChatGPT, Claude, Mistral "Le Chat"/Vibe, Perplexity), with several free Python scripts and the **ChatKeeper** desktop app as alternatives.

3. **The closest thing to a literal "galaxy of dots" is Nomic Atlas** — but it's a DIY embedding workflow, not a chat-specific product, and has a serious privacy caveat on the free tier (maps can be public).

4. **MCP "memory" servers build knowledge graphs from conversations, but going forward, not retroactively** — and most have no built-in visualization (they lean on Obsidian's graph view). Basic Memory and MegaMem are the standouts because they write to Obsidian-compatible markdown; Basic Memory notably also ships CLI importers for historical ChatGPT/Claude data.

5. **Self-hosted middleware (LibreChat, OpenWebUI, Langfuse, Helicone) is the right layer for live capture across providers, but none renders a cross-conversation corpus graph.** Their "graphs" are agent/workflow traces, not a map of your personal chat universe.

6. **A purpose-built cross-provider corpus-graph product basically doesn't exist yet.** The few candidates are obscure hobby projects (e.g., a Vercel-hosted "3D neural map") or roadmap items, not mature tools.

## Details

### Category 1 — Purpose-built apps that visualize the whole corpus as a graph
This is the category the user most wants, and it's the weakest.

- **gpt-neural-visualizer.vercel.app ("Chat History Visualizer Pro")** — markets "Transform your ChatGPT conversations into interactive neural maps... explore connections... 3D visualization," with an "Upload Your Data" flow implying it ingests the ChatGPT export. **However, it is an obscure solo hobby project** (credited on-page to an individual developer, @Sarthak), with no documentation, no repo, no screenshots, and — critically — **no stated privacy model** (unclear whether upload is processed in-browser or on a server). ChatGPT-only. Treat as experimental/unverified; do not put sensitive data into it without confirming local processing.
- **MyChatArchive** and **ctk (Conversation Toolkit)** — the two most genuinely multi-provider corpus tools (MyChatArchive: ChatGPT, Claude, Grok, plus Claude Code/Cursor sessions, with local embeddings; ctk: ChatGPT, Claude, Gemini, Copilot, Cursor). **Both are local-first, free/open-source — but they are semantic *search*/CLI tools, not graph visualizers.** ctk mentions "ad-hoc network analysis" but the primary UI is a terminal/tree view.
- **ChatGPT Data Viewer** (Alexey Grigorev) and similar local viewers — search + a GitHub-style contribution heatmap + stats over your ChatGPT export. Useful, local, free, but the "visualization" is a calendar heatmap and list, **not** a node graph.
- **Verdict:** no polished turnkey cross-conversation graph product exists. The vision is well-articulated in essays but not shipped.

### Category 2 — Obsidian-based pipelines (the recommended route)
Obsidian's **graph view** is the most accessible "mini-universe": one node per note, edges from `[[wikilinks]]`, tags, and (with plugins) unlinked mentions. The work is getting each conversation in as a note and creating connections.

Converters/importers:
- **Nexus AI Chat Importer** (community plugin, `Superkikim/nexus-ai-chat-importer`) — the best multi-provider option. Imports ChatGPT, Claude, Mistral Le Chat/"Vibe," and Perplexity export ZIPs; organizes by `provider/YYYY/MM/`; handles attachments, Claude artifacts, DALL·E images; dedupes across multiple ZIPs; has a CLI. Per the developer's official site (nexus-prod.dev): "This plugin is completely free and has been downloaded 10,000 times. I build and maintain it as a solo developer... around $200/month in development tools," and the GitHub README notes "only about 5 users per month donate." Fully local; free (donation-supported).
- **ChatKeeper** (martiansoftware.com) — a paid one-time desktop app (Win/Mac/Linux) that turns official ChatGPT exports into local markdown + images, and re-syncs future exports in place (preserves timestamps, citations, reasoning, canvas). ChatGPT-focused. Local. Free 30-conversation trial.
- **Free scripts:** `gavi/chatgpt-markdown`, Mk12's `convert-chatgpt-export.js`, and various Python converters turn `conversations.json` into one-markdown-file-per-chat. Free, local, but ChatGPT-only and no auto-linking.
- **Live-capture extensions that write into Obsidian:** "Save ChatGPT to Obsidian," "AI Exporter" (Gemini, Claude, ChatGPT, Perplexity, NotebookLM via Local REST API), and Gemini→Obsidian bulk exporters. These push chats into the vault as you go.

Crucial caveat: **an import alone gives you a graph of mostly disconnected nodes.** Obsidian's graph only draws edges where links/tags exist. To get a real "constellation," you must add connective tissue — shared tags, a semantic-linking plugin, or a concept layer. Options that help:
- **InfraNodus Obsidian plugin** — 3D graph view with AI topic clustering and "structural gap" detection over your notes/backlinks.
- **Khoj** (Obsidian plugin + self-hostable app) — semantic search across the vault; some community graph plugins add AI-embedding-based links; multi-LLM (GPT, Claude, Gemini, Ollama). Note Khoj itself is search/RAG, not a native corpus-graph.
- Semantic/AI backlink plugins that create `[[links]]` from embedding similarity so related conversations actually connect in the graph.

### Category 3 — Browser extensions (live capture across providers)
Two sub-types:
- **Auto-capture archives (no graph):** **Chat Vault** auto-backs up ChatGPT, Claude, Gemini, Grok, DeepSeek, Perplexity into one unified library with search/folders/tags and export to PDF/Markdown/Google Docs/Drive. **Savelore** and **Chat Memo** similarly auto-save across ChatGPT/Claude/Gemini, local-first. These satisfy "live capture" and "unified archive" but **not** the graph requirement — though their Markdown export can feed Obsidian.
- **Single-conversation graph extensions (graph, but wrong scope):** ChatTree (ChatGPT+Claude, exports to Obsidian/Markdown/XML, local processing), KnowTree Conversation Graph (ChatGPT/Claude/Grok), Tangent View, ChatMind Visualizer, Claude Branch Viewer. All visualize branching inside one chat.
- **Context-portability tools:** ContextSwitchAI exports a chat and re-injects it into another provider; not a visualizer.
- **Verdict:** the best combined move is an auto-capture extension (Chat Vault) for coverage + Markdown export into an Obsidian vault for the graph.

### Category 4 — Self-hosted middleware / API proxies (live capture, logging)
- **LibreChat** (MIT) and **OpenWebUI** — unified multi-provider chat UIs (OpenAI, Anthropic, Google, Azure, Ollama, etc.) that store your full history. LibreChat uses MongoDB for history plus optional **Meilisearch** full-text search (opt-in via `SEARCH=true`, syncing from MongoDB through Mongoose middleware hooks; a full re-sync "only triggers when the number of unindexed documents exceeds a threshold defined by `MEILI_SYNC_THRESHOLD` (default: 1000)," delivering "full-text searches... typo tolerance... instant results as they type"). If you route your usage through them, you get a private, self-hosted, searchable archive across providers. Neither has a cross-conversation corpus graph; both support conversation forking/branching only.
- **Langfuse** (open-source, self-hostable) and **Helicone** — LLM observability. They log every call/prompt/response across providers and can render **agent/workflow graphs** and session views — but that's a trace of an app's execution flow, not a semantic map of your personal chat history. Helicone is a proxy requiring one line to change the baseURL to log "across all providers," with a "Generous monthly free tier (10k requests/month)." **Important currency note:** per a 2026 ChatForest review, Helicone was acquired by Mintlify on March 3, 2026 and is now "in maintenance mode... no longer actively developed" (having processed "14 trillion tokens across 16,000 organizations"), and its free-tier log retention is only 7 days — so favor **Langfuse** if you want an actively developed, self-hosted logging backbone.
- **Verdict:** great capture/logging backbone; export their data to Obsidian or Atlas for the actual universe view.

### Category 5 — MCP servers (memory / knowledge graphs from chat)
- **Official MCP Memory Server** (`@modelcontextprotocol/server-memory`, "Knowledge Graph Memory") — stores entities/relations/observations in a local JSONL knowledge graph so Claude remembers across sessions. It's a graph *data structure*, but ships **no visualization** and is populated going-forward, not from historical exports.
- **Basic Memory** (`basicmachines-co/basic-memory`) — the standout for this use case: builds a persistent knowledge graph as **Obsidian-compatible markdown with `[[wikilinks]]`**, so you point Obsidian at the folder and its **graph view renders every note as a node and every `memory://` link as an edge.** It also has CLI importers (`basic-memory import chatgpt`, `basic-memory import claude conversations`), giving a rare retroactive path. Local-first, free/open-source, optional cloud.
- **MegaMem** (`C-Bjorn/MegaMem`) — Obsidian plugin syncing your vault into a **Graphiti-powered temporal knowledge graph** (Neo4j/FalkorDB) with 20+ MCP tools; entities become nodes, AI extracts relationships, facts are timestamped. More powerful/complex; graph lives in a graph DB.
- **mem0 / Zep (Graphiti)** — production agent-memory frameworks that build (temporal) knowledge graphs from conversations. Zep/Graphiti is the state-of-the-art temporal KG; mem0 has an optional graph memory. These are developer infrastructure (for agents), not personal-chat-history visualizers, though Neo4j/FalkorDB backends can be visualized with those DBs' own tools.
- **Verdict:** Basic Memory is the most user-friendly MCP route to an Obsidian-rendered graph; the rest are for developers/agents.

### Category 6 — Second-brain / graph tools that can ingest chat data
- **Obsidian** — recommended hub (covered above).
- **Logseq** — similar local markdown + graph view; the same converters (which output markdown) work.
- **Khoj, Reor, AnyType, TheBrain, Heptabase** — second-brain tools with graph/relationship views; Khoj and Reor are AI-native (semantic links / local embeddings). Any that ingest markdown can take your converted chats.
- **InfraNodus** — mature commercial **text-network** tool: it visualizes a text (or a conversation) as a **word/concept co-occurrence graph** with topic clusters and gap detection. Important: nodes are *concepts*, not conversations, so it answers "what themes run through my chats and where are the blind spots," not "show every conversation as a connected node." It has an Obsidian plugin, MCP server, and browser extension. Freemium; EU-hosted; self-host option.
- **Nomic Atlas** — the best "galaxy of points" aesthetic: upload embeddings and it lays out every datapoint as a dot, clustered by semantic similarity with auto-labeled topics. Per Nomic's official GitHub README (`nomic-ai/nomic`): "Atlas supports datasets from hundreds to tens of millions of points" — it uses UMAP under 50,000 datapoints and the proprietary "Nomic Project" algorithm at 50,000+, rendered via Deepscatter (WebGL), which "can efficiently visualize billions of datapoints in the browser." **There is no chat-specific import**: you export your history, embed each conversation (Nomic Embed or OpenAI), and upload via the Python SDK. Each conversation becomes a dot; proximity encodes similarity (a projection/point-cloud rather than drawn edges). **Privacy caveat:** on the free tier, maps and underlying data can be publicly discoverable — not suitable for private chats unless you use a paid/private deployment. Embeddings can be generated locally, but the map is cloud-hosted.
- **Gephi / Kumu** — general graph-visualization tools; would require you to produce a nodes+edges file yourself (e.g., conversations + similarity edges). Maximum control, most manual work.

### Category 7 — Newer 2025–2026 entrants
- Indie/hobby: the Vercel "3D neural map," `chatgpt-graph-navigator` (roadmap explicitly promises a future "Cross-Conversation View" and "Project-Level... unified graph" — not yet shipped), and personal temporal-KG projects that build a graph from `conversations.json` (visualization still in progress).
- "Chat History Mind Mapper" (Claude Code playbook) — an agent recipe that chunks/summarizes your Claude/ChatGPT export into a **mind map of topics** for import into NotebookLM or Obsidian; clever, but produces a summary mind-map, not a full node-per-conversation universe.
- The overall pattern: lots of manifestos and half-built projects; the mature building blocks are still Obsidian + importers + (optionally) Atlas.

## Recommendations

**Stage 1 — Get everything into one local markdown vault (do this first).**
1. Export your data from each provider (ChatGPT: Settings → Data Controls → Export; Claude: Settings → Export; Gemini: via Google Takeout / manual; plus any local-model logs).
2. Install **Obsidian** + the **Nexus AI Chat Importer** plugin and import the ChatGPT/Claude/Mistral/Perplexity ZIPs. For Gemini and gaps, use "AI Exporter"→Obsidian or a script. This gives you one note per conversation, dated and provider-tagged.
3. Open **Graph view.** You'll immediately see the corpus as nodes — but sparsely connected.

**Stage 2 — Turn a pile of nodes into a connected universe.**
- Add connective tissue: consistent tags, Maps-of-Content notes, and a **semantic/AI backlink plugin** (or the **InfraNodus** or **Khoj** plugins) so related conversations link by meaning, not just manual `[[links]]`. This is what makes the graph feel like a "mini-universe" rather than scattered dust.

**Stage 3 — For the true "galaxy of thousands of dots," add an embeddings map.**
- Embed each conversation and upload to **Nomic Atlas** for a zoomable, topic-clustered point-cloud of your entire history. Use a **private/paid** Atlas deployment or generate embeddings locally if the content is sensitive — the free tier can expose data publicly.

**Stage 4 — For ongoing live capture (so you never have to re-export manually).**
- Lightweight: install **Chat Vault** (auto-captures ChatGPT/Claude/Gemini/Grok/DeepSeek/Perplexity) and periodically export its Markdown into your Obsidian vault.
- Power/privacy: route your usage through self-hosted **LibreChat** or **OpenWebUI** (all providers, full local history), or **Basic Memory** (MCP) so the assistant writes an Obsidian-graph-ready knowledge base as you chat.

**Benchmarks that would change this advice:**
- If **gpt-neural-visualizer** (or any indie tool) publishes a clear local-processing privacy model and multi-provider import → it could become a one-click Stage-1+graph replacement; re-evaluate then.
- If a tool like **chatgpt-graph-navigator** ships its promised cross-conversation view, or **MyChatArchive/ctk** add a semantic graph UI → that would collapse Stages 1–3 into one app.
- If you have **>~10,000 conversations**, prioritize the Atlas/embeddings route over Obsidian's graph, which gets visually cluttered at large node counts (Atlas is built for that scale — "hundreds to tens of millions of points").

## Caveats
- **Terminology trap:** vendors use "graph," "tree," "map," and "mind map" loosely. Confirm whether a tool connects *separate conversations* (what you want) or just messages within one chat (most "graph" extensions), or concepts within text (InfraNodus).
- **Provider export friction is real:** ChatGPT and Claude have clean export ZIPs; **Gemini has no clean bulk JSON export** and typically needs Takeout/HTML or manual saving — it is the weakest link in any all-providers pipeline. Local models depend on whatever your runner (Ollama/LM Studio/OpenWebUI) logs.
- **Privacy is the central trade-off:** Obsidian + local scripts + LibreChat/OpenWebUI keep data on your machine; cloud maps (Nomic Atlas free tier), some browser extensions, and any "upload your data" web app may transmit or expose your conversations. Verify local vs. cloud before uploading sensitive chats.
- **Tool volatility:** this space moves fast and consolidates — Helicone, for example, went into maintenance mode after a March 2026 acquisition. Favor actively maintained, open-source, local-first components (Obsidian, Nexus, LibreChat, Langfuse, Basic Memory) for anything you want to rely on long-term.
- **Maturity:** the retroactive-import + Obsidian-graph route is proven and stable; the "single tool that does everything including a cross-conversation semantic universe" does not yet exist as a polished product — you are assembling a pipeline, and that's currently the honest state of the art.
- **Effort scales with fidelity:** an auto-capture extension is ~10 minutes; a linked Obsidian vault is an afternoon; a private Nomic Atlas embedding map is a scripting task; a fully self-hosted live-capture proxy is a weekend project.