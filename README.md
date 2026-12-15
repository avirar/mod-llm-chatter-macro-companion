# mod-llm-chatter Macro Companion (v0.2)

Client addon for the AzerothCore `mod-llm-chatter` macro-assistance
feature: a conversation pane to talk to the server LLM and a macro
canvas that enforces the 3.3.5a whole-macro limit (255 characters,
verified against the client's own `Blizzard_MacroUI` edit box).

The editing model is harness-style: the LLM sees the canvas as
numbered lines, issues targeted per-line edits (`EDIT` / `INSERT` /
`DELETE`), the server applies and validates them, streams the edits
back as opcodes, and closes every turn with a full `MACRO` burst
that reconciles the canvas with the server's validated state.

```
┌─ Macro Companion ────────────────────────────────┐
│  conversation pane (left)     │ macro canvas     │
│  [scrolling history]          │ [255-char edit  │
│  [You] refinement request     │  box + meter]   │
│  [LLM] Edited line 3: ...     │                 │
│  [Macro mode: OFF] [input] [Send]                │
│             [Open Macro Editor] [Copy] [Clear]   │
└──────────────────────────────────────────────────┘
```

## Install

Copy the `MacroCompanion/` folder into the game's
`Interface/AddOns/` directory and `/reload` (or relog). Slash
commands: `/llmc` or `/macrocompanion` (toggle window),
`/llmc clear`, `/llmc help`.

The window is movable (drag the title bar); position and canvas
draft persist in `MacroCompanionDB` saved variables.

## Protocol

### Client → server (proven `.llmc` command channel)

Sent with `SendChatMessage(text, "SAY")`. The server consumes
`.`-prefixed command lines before chat broadcast, so nothing is
visible in world chat.

| Command | Meaning |
|---|---|
| `.llmc companion hello` | Handshake on `PLAYER_LOGIN`; server flags the session as companion-capable and answers `HELLO~<version>` |
| `.llmc companion canvasput <seq> <total> <chunk>` | Canvas upload, sent before an `ask` whenever the canvas drifted from what the server last sent. Percent-encoded (spaces included), 200 chars/chunk, server joins in `seq` order then decodes |
| `.llmc companion ask <text>` | Conversation turn (≤200 chars of request text; the 3.3.5 client caps the whole line at 255) |
| `.llmc macro <text>` | The shipped macro request (macro-mode button); works today with visible system-line results, companion routing later |

### Server → client (hidden LANG_ADDON packets)

Server sends chat packets with `LANG_ADDON` (the module's
MultiBot-bridge TX pattern: `BuildChatPacket(data, chatType,
LANG_ADDON, player, nullptr, wire)` + `SendDirectMessage`). The
client delivers them as `CHAT_MSG_ADDON(prefix, msg, channel,
sender)`; the addon resolves the wire defensively because the exact
field split of server-built packets is client-implementation
detail — both "client split at the tab" (`prefix="LLMC"`,
`msg="OP~payload"`) and "wire whole" (`msg="LLMC\tOP~payload"`)
are handled.

Wire format (mirrors the module's `MBOT\t<op>~<payload>`
convention): `LLMC\t<OP>~<payload>`

| Opcode | Payload | Addon behavior |
|---|---|---|
| `HELLO` | protocol version | "Connected" line in the conversation pane |
| `ASK_REPLY` | prose text | conversation line (assistant color) |
| `EDIT` | `<lineNo>~<newLineText>` | replaces the line; logs `Edited line N: …` |
| `INSERT` | `<afterNo>~<newText>` | inserts after the line (0 = top); logs |
| `DELETE` | `<lineNo>` | removes the line; logs |
| `MACRO_BEGIN` | — | clears the canvas, starts a burst |
| `MACRO` | one macro line | appends a line (turn-end reconciliation burst) |
| `MACRO_DONE` | — | clears dirty tracking, hints at Copy / open editor |
| `MACRO_NOTE` | validator/repair notes | amber conversation line |
| `ERROR` | reason text | red conversation line |

Unknown opcodes are shown verbatim (development aid). Out-of-range
line numbers in `EDIT`/`INSERT`/`DELETE` are refused with a note —
the reconciliation burst is authoritative if the client and server
ever disagree (e.g. after hand edits).

The addon also installs a `CHAT_MSG_SYSTEM` filter that swallows
`CHATTER_ADDON*` lines — the existing addon-protocol responses
that only the Chatter Companion UI knows how to render. A real
Chatter Companion can be installed alongside; both filters
suppress the same prefix.

## Canvas mechanics

- The canvas is a multiline `EditBox` with `letters="255"` and
  `countInvisibleLetters="true"` — the same attributes as
  Blizzard's macro editor, so the client hard-caps input at the
  real limit.
- Live meter (`GetNumLetters()`): green below 200, amber 200–254,
  red + `LIMIT` at 255, plus a line count.
- **Dirty tracking**: any user keystroke marks the canvas dirty;
  the next `ask` uploads it via `canvasput` first, so the LLM
  always edits the player's real lines (hand edits included).
  Server-driven updates (opcodes, bursts) apply without marking
  dirty.
- **Open Macro Editor** calls the client's own `ShowMacroFrame()`
  (the main menu Macros button entry point), so the player gets the
  normal Macros window and creates or edits a macro there.
- **Copy** handles the clipboard the only way 3.3.5a allows: the
  client exposes no clipboard API to addons (its CSimpleEditBox copies
  highlighted text only from the key handler on Ctrl+C / Ctrl+X /
  Ctrl+Insert / Shift+Delete). The button focuses the canvas, selects
  all of it (re-asserted on the next frame in case the button's
  mouse-up moves focus), shows an on-screen "press Ctrl+C to copy"
  message and logs the hint; Ctrl+V then pastes into the macro
  editor's body field.

## Tests

`tests/stub_test.lua` runs under plain `lua5.1` (no WoW needed):

```
lua5.1 tests/stub_test.lua
```

It stubs the UI frames and exercises the protocol logic: hello,
dirty-canvas chunking + ask ordering, percent round-trip,
`EDIT`/`INSERT`/`DELETE` application, bounds refusal, burst
reconciliation, the meter string, and both wire-split shapes.
Everything else (frames, scrolling, macro editor handoff, ElvUI
coexistence) needs the game — see the checklist below.

## Server side (shipped in mod-llm-chatter)

The module implements the whole server half; this addon needs a
worldserver build + bridge restart that includes it:

1. C++ (`LLMChatterCommand.cpp`): `.llmc companion` —
   `hello` (session flag + hidden `HELLO~2` packet),
   `canvasput` (per-player staging, same chunk rules and 60 s
   TTL as the profile `put`), `ask` (consumes the staged canvas —
   an incomplete upload is refused — decodes it, clamps it to the
   client's 255-character cap, and queues `player_companion_chat`
   with request + canvas). Refusals (usage, length, cooldown,
   disabled) are `CHATTER_ADDON ERROR` lines, which this addon
   decodes into the pane.
2. C++ (`LLMChatterDelivery.cpp`): `companion` channel — each row
   becomes one hidden `LLMC\t<message>` LANG_ADDON packet to the
   addressee's session; the `system`-row machinery is reused
   (staggered `deliver_at`, sequence gate, retry, stale sweep).
   Drop reasons: `companion_addressee_gone`, `companion_disabled`.
3. Config: `LLMChatter.Companion.Enable` (default 1) and
   `LLMChatter.Companion.CooldownSeconds` (default 10, per-player
   turn window).
4. Python (`chatter_companion.py`): prompt = the shared 3.3.5a
   macro syntax guide + the editing protocol + the numbered
   canvas + the request; the model replies with one JSON object
   (`reply`, `edits[]`, optional full `macro` replacement); the
   handler applies the edits sequentially (same semantics as the
   client's opcodes), validates with `chatter_macro.validate_macro`,
   repairs up to two failures, then delivers
   `ASK_REPLY` → edit opcodes → `MACRO_NOTE` → reconciling burst.
   A pure question (no canvas change) answers with `ASK_REPLY`
   alone. Rows stagger at 0.5 s + 0.35 s/line.
5. SQL: `player_companion_chat` ENUM migration
   (`20261215_companion_chat_event.sql`, idempotent).

The addon's `CHATTER_ADDON` filter still matters: non-error
protocol lines (from other `.llmc` use) stay out of chat, and
`ERROR` lines are decoded into the conversation pane.

## In-game test checklist (first session)

- [ ] Window opens/moves/persists; ElvUI skinning acceptable
- [ ] `/llmc` toggle + input focus
- [ ] `CHAT_MSG_ADDON` delivery: which wire shape the client
      produces for server LANG_ADDON packets (both are handled,
      but note which one fires)
- [ ] `SendChatMessage(".llmc …", "SAY")` echo: confirm command
      lines do NOT appear in the player's chat history
- [ ] Mouse-wheel history scroll (`SetVerticalScroll` presence)
- [ ] Canvas meter colors + `letters=255` hard cap
- [ ] Open Macro Editor: the Macros window opens (left panel)
- [ ] Copy: canvas focused + all selected, Ctrl+C then Ctrl+V
      into a macro body pastes the exact text
- [ ] canvasput staging survives the chunk order under load
- [ ] MACRO burst rendering (line order, no truncation)

## Era-API verification sources

All 3.3.5a API claims above were checked against sources on this
realm's data: `wow-client-data/Interface/AddOns/Blizzard_MacroUI`
(EditBox `letters="255"`, `GetNumLetters`, `UIPanelCloseButton`,
`UIPanelScrollFrameTemplate` patterns), `FrameXML/UIParent.lua`
(`ShowMacroFrame`) and `UIPanelTemplates.lua` (`HighlightText`),
and `DBM-Core`
(`CHAT_MSG_ADDON(prefix, msg, channel, sender)`), plus the module's
own `SendMultiBotAddonPacket` TX and `TryExtractMultiBotPayload` RX
(`MBOT\t<op>~<payload>`) in `mod-llm-chatter/src/LLMChatterGroup.cpp`,
and AceGUI-3.0's `SetVerticalScroll`/`UpdateScrollChildRect` usage.
