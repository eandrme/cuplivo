# Tide personal build (Cuplivo v6.5.0)

This repository is a personal, standalone copy of [`cuplivo/cuplivo`](https://github.com/cuplivo/cuplivo)
at `v6.5.0` (GitHub only allows one fork of the Kelivo network per account, and
`eandrme/kelivo` already is that fork). It is not intended to be upstreamed.

## What changed

### Memory v2
- Schema **10** (fork-only): `memory_entry_rows` now accepts `experience` memories and the
  `cold` strength state. New metadata lives in the existing JSON payload, so backup and
  sync keep their existing shape.
- `MemoryEntry` gained `experience`, `cold`, `valence` / `arousal` / `importance` /
  `affectKnown`, `strength` / `lastDecayAt`, `archiveReason`, `pinned`, and the
  `offline` / `thought` / `legacy` sources.
- Injection adds `<self_memory>` (the current assistant's latest 5 experiences) and
  `<self_thoughts>` (its top 3 open thoughts) after the four user-memory blocks, and the
  injected-prefix parser understands both.
- `memory_reinforce` was added; `memory_read/search/edit` stay user-memory-only.
- Auto extraction parses optional `valence` / `arousal` / `importance` / `pinned`
  attributes and Smart Add carries them into NEW / MERGE / CONFLICT.
- Daily maintenance (once per local day, on app start): strength decay with Tide's tau
  formula, identity/instruction/pinned exemptions, `cold` below 0.5 and archived below
  0.3 after 7 days; no nightly affect drift. Low-arousal thoughts are archived in the same
  pass.
- Multi-assistant: user memories keep Cuplivo's global/assistant scopes; `experience`
  memories are always assistant-scoped; self memory and thoughts are filtered by
  assistant.

### Thoughts (念头)
- Per-assistant `ThoughtEntry` stored in `extension_entity_rows` (`kind='thought'`,
  `owner_id=assistantId`), with open / resolved / shelved / dropped, dedupe (Jaccard ≥ 0.6),
  an open limit of 30, 14→30-day shelving, low-arousal archiving, and a 3-item pocket
  (auto-picks 3 by default).
- Before a free-time `write_note` adds thoughts, thoughts that share tokens with existing
  open ones go through a Cuplivo-memory-style `NEW / MERGE / SKIP` prompt; a merge updates
  the existing thought's content instead of creating another. No extra call is made when
  there is no token-overlap candidate.
- Resolving a thought writes an assistant `experience` memory with source `thought`.
- Settings → Memory → 念头 shows open/archived thoughts and the pocket for each assistant,
  lets the user add/close/restore thoughts, and has the free-time toggle.

### App-local free time
- Replaces Tide's backend FREE state machine. One bounded tool session runs after about
  30 minutes without messages (or on a due self-wake), at most 3 times per local day
  globally, only while the app is alive; a resume catches up once. There is no native
  alarm/foreground service for free time.
- The prompt now explicitly asks the model to review its thoughts, recent conversation and
  memories and write new thoughts/experiences when it finds something, including when the
  pocket is empty. It also injects the previous free-time digest and recent self-task
  results. Settings → Memory → 念头 has an "立即运行自由时间" debug button and a last-run
  panel (tool calls, counts, errors, recent self-task results); a manual run does not
  spend the daily quota.
- Tools offered to the model: `thoughts`, `review_thought`, `choose_thoughts`,
  `write_note`, `schedule_wake`, `send_proactive`, `schedule_self_task`. Free time does
  **not** expose MCP directly. `write_note` stores assistant `experience` memories and
  new thoughts; `schedule_wake` stores a per-assistant wake time.
- `send_proactive` delivers one model-written message per free session through the same
  durable-message + "Ta的来信" notification path (quiet hours 23:30–07:00 are refused and a
  pending care time is cleared to avoid a double letter).
- `schedule_self_task` books a one-shot task (5–1440 minutes ahead, at most 3 pending per
  assistant) through `ScheduledTasksService`. The scheduled-task runner then connects MCP
  and runs the normal chat tool stack. Tasks carry `origin=assistant` when authored by the
  model (including app-control-created tasks); user-created tasks keep `origin=user`.
- Assistant-authored tasks execute with the task prompt injected as system context while
  only a marker is stored in the user turn. The trigger message is hidden in the chat; the
  result is rendered as a collapsed "自由时间已完成任务" card that expands to the tool
  process and final reply, with no notification. A compact result digest is appended per
  assistant and shown in the next free time / care letter.
- Approval-requiring MCP tools are filtered out of unattended scheduled-task tool
  definitions unless the conversation is in full-access mode.
- Every free session stores a compact per-assistant activity digest (tool names, short
  arguments/results, note results). "Ta的来信" injects it into the letter prompt as
  optional background; whether the letter mentions it is the model's decision.
- The "Ta的来信" (proactive care) flow keeps its existing native trigger/notification
  code, but its decision and letter prompts now receive the Tide memory snapshot
  (profile + memories + self memory + thoughts) instead of the old assistant memories.

## Deliberate cuts from Tide v2
- No FastAPI/web/Kelivo mirror/OpenAI-compat/MCP runtime/cron/ntfy; the app is the whole
  runtime.
- No FTS5/jieba: Cuplivo's CJK bigram tokenizer + normalized LIKE is enough at personal
  memory sizes.
- No `evidence`, `supersedes`/lineage, recall counters, nightly V/A drift, legacy
  compatibility aliases, fake feed tools, or Tide's full proactive-message state machine
  and A/W/C FREE state machine. Proactive messages remain owned by the care flow, with
  free time able to send one explicit message per session.
- Thoughts' UI labels currently use literal Chinese strings, not ARB entries.

## Known limitations
- Schema 10 is not readable by Kelivo 1.3.10; the Kelivo-target export is kept for the
  existing backup code but schema-10 archives are not promised to import into Kelivo.
- Free time does not run while the app is closed; it runs on the next foreground resume.
  Self-scheduled tasks use Cuplivo's existing scheduled-task alarm path and can execute
  after free time has ended. Proactive care keeps its native alarm/foreground-service
  path.
- iOS/desktop are not part of this fork's test target; only Android is targeted.
- The plugin system is left untouched; the core memory/thoughts/free-time features are
  native Dart because plugins have no prompt injection, background scheduler, or access
  to the app database in v6.5.0.

## Build
- Flutter 3.47.6 / Dart 3.13.5, same as upstream.
- Android APK is built by GitHub Actions (`release.yml`, workflow dispatch with only
  `build_android=true`).
- The release signing config explicitly enables v1 (JAR) as well as v2/v3 signing.
  Honor/Huawei package installers reject v2-only APKs with "该安装包未包含任何证书".
- Local checks:
  ```bash
  dart analyze --fatal-infos lib test
  flutter test test/core/services/memory test/core/services/thoughts test/core/services/tide
  ```
