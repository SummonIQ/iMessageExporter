<!-- SUMMONIQ-OSS-HEADER:START -->
<div align="center">

  <h1>iMessageExporter</h1>
  <p>Native macOS app for browsing local Messages chats and exporting conversations to TXT, CSV, JSON, or HTML.</p>

  <p>
    <a href="https://github.com/SummonIQ/iMessageExporter"><img alt="Repository" src="https://img.shields.io/badge/github-SummonIQ%2FiMessageExporter-24292f?logo=github"></a>
    <a href="https://unlicense.org/"><img alt="License: Unlicense" src="https://img.shields.io/badge/license-Unlicense-blue.svg"></a>
  </p>

</div>

---
<!-- SUMMONIQ-OSS-HEADER:END -->

# iMessage Exporter

A native macOS desktop app (SwiftUI) that lets you browse every conversation
in `~/Library/Messages/chat.db`, select one or many, and export them as
**TXT / CSV / JSON / HTML** — with an optional **Ask AI** sheet for honest,
no-holds-barred analysis of any conversation using your OpenAI key.

Messages reading and exporting are fully local. The **Ask AI** sheet is the
only feature that sends data off-device, and only over HTTPS to OpenAI, and
only for the chats you explicitly point it at.

## Build & run

The project is a Swift Package (no Xcode project needed, but you can open the
folder in Xcode if you want).

```bash
cd iMessageExporter
chmod +x build.sh
./build.sh
```

That will:

1. `swift build -c release`
2. Wrap the binary into a real `iMessageExporter.app` bundle
3. Ad-hoc codesign it so macOS will launch it
4. Open it

Other modes:

```bash
./build.sh debug   # faster compile
./build.sh run     # no .app bundle, just `swift run`
```

## Permissions

The app needs **Full Disk Access** to read `~/Library/Messages/chat.db`.
The first time you launch it, go to:

> System Settings → Privacy & Security → **Full Disk Access** → `+`
> → pick `iMessageExporter.app` (or `Terminal` if you ran `swift run`)

Then relaunch. If it still can't open the DB, the app shows an error screen
with a one-click button to the right Settings pane.

It will also ask for **Contacts** access on first launch so it can display
real names instead of phone numbers.

## Using it

- **Sidebar:** all chats, newest first. Type in the search box to filter.
- **Click a chat** to view it in the detail pane (iMessage-style bubbles).
- **Click the circle** next to any chat to multi-select.
- **⌘E** or the Export button opens the export sheet:
  - 1 chat selected → saves a single file
  - Multiple → saves a zip containing one file per chat
- **⌘K** or the Ask AI button opens the AI chat sheet (see below).
- Toggle **Reactions** on/off in the detail pane to include or skip tapbacks.
- **Filter messages** search at the top of the detail pane does a case-insensitive substring search over text.

## Ask AI (OpenAI integration)

Click **Ask AI** in the toolbar or press **⌘K**. The sheet walks you through:

1. **Context source** — which chats the AI actually sees:
   - *Current chat* — the one open in the detail pane
   - *Selected chats* — everything checkbox-selected in the sidebar
   - *All chats* — sends a metadata summary only (message counts, participants, last-active dates). Sending every message from every chat would blow any model's context window.
2. **How to pack it** — two modes:
   - *Direct transcript* — paste the raw messages into context. Fast, no extra API calls. If the conversation is longer than ~400k characters (roughly 10k+ messages), middle messages get dropped (head + tail kept, gap marked).
   - *Full-conversation digest* — map-reduce. The app splits the whole transcript into slices of N messages (default 500), has a cheap summarizer model (default `gpt-4o-mini`) write a dense structured summary of each slice, and then feeds all the summaries to the main model as ground truth. Lets you reason across arbitrarily long conversations — a 27k-message chat becomes ~55 slices ≈ ~40–80k chars of digest. Digests are cached to disk keyed by (chat, last-message-date, message count, chunk size, summarizer model), so a second chat on the same conversation loads instantly.
3. **Analysis lens** — four preset system prompts:
   - *Honest analyst* — direct, two-sided patterns, specific quotes. No flattery, no moralizing.
   - *Relationship dynamics* — describes escalation/repair patterns without pathologizing.
   - *Draft-a-response coach* — drafts replies in your voice.
   - *Free-form assistant* — open-ended; ask anything about the conversation.
4. **Model** — any model your API key can access. Default `gpt-4o`; `gpt-4o-mini` is cheapest.

After you click **Build / refresh context** you'll see how many characters were packed in (direct mode) or a progress bar as each chunk is summarized (digest mode). Hit **Start chat** and the AI opens with a persona-specific opening analysis. From there it's a regular chat — type a question (or "draft a reply to this specific message"), ⌘-Return to send, Stop to cancel a stream, Export chat to save the transcript.

**Digest cache** lives at `~/Library/Application Support/iMessageExporter/digests/` as one JSON file per digest. Delete a file to force a rebuild.

**Where the key comes from.** The app looks up `OPENAI_API_KEY` in this order:

1. Process environment variable
2. `~/Projects/.env.global`
3. `~/Projects/.env`
4. Any `~/Projects/*/.env` or `~/Projects/*/.env.local`

If none match, you can paste a key into the sheet (not persisted).

**Privacy note.** When you use Ask AI, the transcript text you included in the context is sent to OpenAI over HTTPS. Nothing else (images, attachment bytes, your other chats) is sent — only the chats you explicitly pointed at.

## Formats

| Format | Best for |
| --- | --- |
| **TXT** | Human reading, quick `grep`. Day headers + ISO timestamps. |
| **CSV** | Excel / Numbers / pandas. One row per message. Includes ISO + local times, sender, is_from_me, service, item_type, associated_message_type, rowid, guid. |
| **JSON** | Programmatic analysis. Pretty-printed, sorted keys. |
| **HTML** | Share or print — styled iMessage-style bubbles with light/dark mode. |

## How it works

- `ChatStore.swift` — opens `chat.db` read-only via the SQLite C API, enumerates handles / chats / participants, loads messages for a given chat.
- `AttributedBodyDecoder.swift` — some modern messages store text only in the binary `attributedBody` (typedstream) BLOB. The decoder tries `NSUnarchiver` via the Objective-C runtime first, then falls back to a byte-level scan that finds the `NSString` marker and reads the length-prefixed UTF-8 payload.
- `Exporter.swift` — four format renderers that operate on the same `Message` model.
- `App.swift` — SwiftUI views: `NavigationSplitView`, chat list with multi-select, message detail pane with day grouping, export sheet with `NSSavePanel`.

## Project layout

```
iMessageExporter/
├── Package.swift
├── build.sh
├── README.md
└── Sources/
    └── iMessageExporter/
        ├── App.swift                   # @main, all SwiftUI views
        ├── ChatStore.swift             # SQLite access + data models
        ├── AttributedBodyDecoder.swift # typedstream decoder
        ├── Exporter.swift              # TXT / CSV / JSON / HTML renderers
        ├── EnvLoader.swift             # finds OPENAI_API_KEY in ~/Projects/.env*
        ├── OpenAIClient.swift          # streaming chat-completions client
        ├── AIChatView.swift            # Ask AI sheet + context builder
        └── DigestManager.swift         # map-reduce chunked summaries + on-disk cache
```

## Notes / limits

- Read-only: the app never writes to `chat.db`.
- Attachment **file contents** are not copied — the export lists attachment filenames only. (If you want the actual images/videos bundled into the export, that's a follow-up — let me know.)
- The `message.date` column is stored as Apple cocoa-epoch (2001-01-01) nanoseconds on modern macOS, seconds on older versions. The app autodetects and converts.
- Reaction codes: `2000 loved · 2001 liked · 2002 disliked · 2003 laughed · 2004 emphasized · 2005 questioned`. `3000-3005` mean the reaction was removed.
