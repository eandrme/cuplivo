import 'dart:math';

import '../../database/extension_entity_store.dart';
import '../../models/memory_entry.dart';
import '../../models/thought_entry.dart';
import '../memory/memory_repository.dart';
import '../memory/memory_tokenizer.dart';
import 'tide_state_store.dart';

class ThoughtLimitException implements Exception {
  const ThoughtLimitException(this.message);
  final String message;

  @override
  String toString() => message;
}

class ThoughtNotFoundException implements Exception {
  const ThoughtNotFoundException(this.id);
  final String id;

  @override
  String toString() => 'thought not found: $id';
}

class ThoughtValidationException implements Exception {
  const ThoughtValidationException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Tide's thoughts (念头): open → resolved / shelved / dropped, plus a small
/// per-assistant pocket carried into free time. Stored in
/// `extension_entity_rows` so it needs no schema change.
class ThoughtRepository {
  ThoughtRepository({
    required this.store,
    required this.memories,
    required this.state,
  });

  static const String kind = 'thought';
  static const int openLimitDefault = 30;
  static const int pocketLimit = 3;
  static const double dedupeScore = 0.6;
  static const List<int> shelveDays = <int>[14, 30];
  static const int reviewIntervalDays = 14;

  final ExtensionEntityStore store;
  final MemoryRepository memories;
  final TideStateStore state;

  /// Open + processed entries for one assistant. [status] filters; null means
  /// every status. Ordered newest first for the UI.
  Future<List<ThoughtEntry>> listForAssistant(
    String assistantId, {
    ThoughtStatus? status,
    int? limit,
    bool newestFirst = true,
  }) async {
    final rows = await store.listByKind(kind);
    final out = <ThoughtEntry>[];
    for (final row in rows) {
      if (row.ownerId != assistantId) continue;
      final entry = ThoughtEntry.fromPayload(
        row.payload,
        assistantId: assistantId,
      );
      if (status != null && entry.status != status) continue;
      out.add(entry);
    }
    out.sort(
      newestFirst
          ? (a, b) => b.createdAt.compareTo(a.createdAt)
          : (a, b) => a.createdAt.compareTo(b.createdAt),
    );
    if (limit != null && out.length > limit) {
      return out.sublist(0, limit);
    }
    return out;
  }

  Future<List<ThoughtEntry>> listAll({ThoughtStatus? status}) async {
    final rows = await store.listByKind(kind);
    final out = <ThoughtEntry>[];
    for (final row in rows) {
      final assistantId = row.ownerId;
      if (assistantId == null || assistantId.isEmpty) continue;
      final entry = ThoughtEntry.fromPayload(
        row.payload,
        assistantId: assistantId,
      );
      if (status != null && entry.status != status) continue;
      out.add(entry);
    }
    out.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return out;
  }

  /// Open thoughts, earliest `nextReviewAt` first. This is the order used for
  /// prompt injection and for the pocket's automatic pick.
  Future<List<ThoughtEntry>> openForAssistant(
    String assistantId, {
    int? limit,
  }) async {
    final open = await listForAssistant(
      assistantId,
      status: ThoughtStatus.open,
      newestFirst: false,
    );
    open.sort((a, b) {
      final aDue = a.nextReviewAt ?? a.createdAt;
      final bDue = b.nextReviewAt ?? b.createdAt;
      final byDue = aDue.compareTo(bDue);
      if (byDue != 0) return byDue;
      return a.id.compareTo(b.id);
    });
    if (limit != null && open.length > limit) {
      return open.sublist(0, limit);
    }
    return open;
  }

  /// Open thoughts that share at least one token with [content], best match
  /// first. Used as candidates for the model-assisted merge before adding a
  /// new thought; an empty result means no LLM call is needed.
  Future<List<ThoughtEntry>> similarOpen({
    required String assistantId,
    required String content,
    int limit = 5,
  }) async {
    final open = await openForAssistant(assistantId);
    final base = _tokens(content);
    final scored = <({double score, ThoughtEntry entry})>[];
    for (final entry in open) {
      final score = _score(base, _tokens(entry.content));
      if (score > 0) scored.add((score: score, entry: entry));
    }
    scored.sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      if (byScore != 0) return byScore;
      return b.entry.updatedAt.compareTo(a.entry.updatedAt);
    });
    return [for (final item in scored.take(limit)) item.entry];
  }

  Future<ThoughtEntry?> get(String id, String assistantId) async {
    final row = await store.get(kind, id);
    if (row == null || row.ownerId != assistantId) return null;
    return ThoughtEntry.fromPayload(row.payload, assistantId: assistantId);
  }

  /// `think`: dedupe similar open thoughts (Jaccard ≥ 0.6), enforce the open
  /// limit, then insert. A duplicate updates the existing entry and is
  /// returned unchanged in status.
  Future<ThoughtEntry> create({
    required String assistantId,
    required String content,
    String source = 'manual',
    String? originMemoryId,
    String? originUtteranceId,
    double valence = 0.0,
    double arousal = 0.3,
    bool affectKnown = false,
    double importance = 0.5,
    DateTime? nextReviewAt,
    DateTime? now,
  }) async {
    final text = _normalize(content);
    if (text.length < 2) {
      throw const ThoughtValidationException('念头内容太短');
    }
    final clipped = text.length > 500 ? text.substring(0, 500) : text;
    final stamp = (now ?? DateTime.now()).toUtc();
    final open = await listForAssistant(
      assistantId,
      status: ThoughtStatus.open,
      newestFirst: true,
    );
    final tokens = _tokens(clipped);
    for (final existing in open) {
      if (_score(tokens, _tokens(existing.content)) >= dedupeScore) {
        final updated = existing.copyWith(
          content: clipped,
          affectKnown: affectKnown || existing.affectKnown,
          valence: affectKnown ? valence : existing.valence,
          arousal: affectKnown ? arousal : existing.arousal,
          updatedAt: stamp,
        );
        await _save(updated);
        return updated;
      }
    }
    if (open.length >= openLimitDefault) {
      throw const ThoughtLimitException('open 念头已达到 30 条上限');
    }
    final entry = ThoughtEntry(
      id: ThoughtEntry.newId(),
      assistantId: assistantId,
      content: clipped,
      status: ThoughtStatus.open,
      valence: valence.clamp(-1.0, 1.0).toDouble(),
      arousal: arousal.clamp(0.0, 1.0).toDouble(),
      affectKnown: affectKnown,
      importance: importance.clamp(0.0, 1.0).toDouble(),
      source: source,
      originMemoryId: originMemoryId,
      originUtteranceId: originUtteranceId,
      nextReviewAt:
          nextReviewAt?.toUtc() ??
          stamp.add(const Duration(days: reviewIntervalDays)),
      createdAt: stamp,
      updatedAt: stamp,
    );
    await _save(entry);
    return entry;
  }

  Future<void> updateContent({
    required String id,
    required String assistantId,
    required String content,
    DateTime? now,
  }) async {
    final entry = await get(id, assistantId);
    if (entry == null) throw ThoughtNotFoundException(id);
    final text = _normalize(content);
    if (text.isEmpty) {
      throw const ThoughtValidationException('内容不能为空');
    }
    final clipped = text.length > 500 ? text.substring(0, 500) : text;
    await _save(
      entry.copyWith(
        content: clipped,
        updatedAt: (now ?? DateTime.now()).toUtc(),
      ),
    );
  }

  /// One of the three exits. Resolving writes an assistant `experience`
  /// memory containing the resolution.
  Future<ThoughtEntry> review({
    required String id,
    required String assistantId,
    required ThoughtStatus target,
    String? resolution,
    String? reason,
    DateTime? now,
  }) async {
    if (target == ThoughtStatus.open) {
      throw const ThoughtValidationException(
        'status 只能是 resolved/shelved/dropped',
      );
    }
    final entry = await get(id, assistantId);
    if (entry == null) throw ThoughtNotFoundException(id);
    if (entry.status != ThoughtStatus.open) {
      throw const ThoughtValidationException('只能处理 open 念头');
    }
    final stamp = (now ?? DateTime.now()).toUtc();
    ThoughtEntry next;
    switch (target) {
      case ThoughtStatus.resolved:
        final text = _normalize(resolution ?? '');
        if (text.isEmpty) {
          throw const ThoughtValidationException('想通需要一句具体的 resolution');
        }
        final clipped = text.length > 500 ? text.substring(0, 500) : text;
        final memory = await memories.create(
          scope: MemoryScope.assistant,
          assistantId: assistantId,
          type: MemoryType.experience,
          content: clipped,
          source: MemorySource.thought,
          valence: entry.valence,
          arousal: entry.arousal,
          importance: max(0.5, entry.importance),
          affectKnown: entry.affectKnown,
          relatedIds: [if (entry.originMemoryId != null) entry.originMemoryId!],
        );
        next = entry.copyWith(
          status: ThoughtStatus.resolved,
          resolution: clipped,
          resolvedMemoryId: memory.id,
          archivedAt: stamp,
          archiveReason: 'resolved',
          reviewCount: entry.reviewCount + 1,
          updatedAt: stamp,
        );
      case ThoughtStatus.shelved:
        final days = shelveDays[min(entry.shelveCount, shelveDays.length - 1)];
        next = entry.copyWith(
          status: ThoughtStatus.shelved,
          shelvedUntil: stamp.add(Duration(days: days)),
          shelveCount: entry.shelveCount + 1,
          reviewCount: entry.reviewCount + 1,
          updatedAt: stamp,
        );
      case ThoughtStatus.dropped:
        next = entry.copyWith(
          status: ThoughtStatus.dropped,
          archivedAt: stamp,
          archiveReason: (reason == null || reason.trim().isEmpty)
              ? 'dropped'
              : reason.trim(),
          reviewCount: entry.reviewCount + 1,
          updatedAt: stamp,
        );
      case ThoughtStatus.open:
        throw StateError('unreachable');
    }
    await _save(next);
    await _removeFromPocket(assistantId, id);
    return next;
  }

  Future<ThoughtEntry> restore({
    required String id,
    required String assistantId,
    DateTime? now,
  }) async {
    final entry = await get(id, assistantId);
    if (entry == null) throw ThoughtNotFoundException(id);
    final next = entry.copyWith(
      status: ThoughtStatus.open,
      clearResolution: true,
      clearResolvedMemoryId: true,
      clearShelvedUntil: true,
      clearArchivedAt: true,
      clearArchiveReason: true,
      updatedAt: (now ?? DateTime.now()).toUtc(),
    );
    await _save(next);
    return next;
  }

  /// Nightly: open thoughts with known low arousal (below 0.2) and at least
  /// 14 days old are archived as dropped/low_arousal.
  Future<int> archiveLowArousal({DateTime? now}) async {
    final stamp = (now ?? DateTime.now()).toUtc();
    final cutoff = stamp.subtract(const Duration(days: 14));
    final rows = await store.listByKind(kind);
    var archived = 0;
    for (final row in rows) {
      final assistantId = row.ownerId;
      if (assistantId == null || assistantId.isEmpty) continue;
      final entry = ThoughtEntry.fromPayload(
        row.payload,
        assistantId: assistantId,
      );
      if (entry.status != ThoughtStatus.open ||
          !entry.affectKnown ||
          entry.arousal >= 0.2 ||
          entry.createdAt.isAfter(cutoff)) {
        continue;
      }
      await _save(
        entry.copyWith(
          status: ThoughtStatus.dropped,
          archivedAt: stamp,
          archiveReason: 'low_arousal',
          updatedAt: stamp,
        ),
      );
      await _removeFromPocket(assistantId, entry.id);
      archived++;
    }
    return archived;
  }

  Future<List<ThoughtEntry>> pocketFor(String assistantId) async {
    final ids = await state.readPocket(assistantId);
    if (ids.isEmpty) return const <ThoughtEntry>[];
    final out = <ThoughtEntry>[];
    for (final id in ids.take(pocketLimit)) {
      final entry = await get(id, assistantId);
      if (entry != null && entry.status == ThoughtStatus.open) out.add(entry);
    }
    return out;
  }

  /// Makes sure a free session has a pocket: keeps an existing valid pocket,
  /// otherwise picks up to [pocketLimit] earliest-due open thoughts. Returns the
  /// pocket so it can be injected into the startup prompt.
  Future<List<ThoughtEntry>> ensurePocket(String assistantId) async {
    final existing = await pocketFor(assistantId);
    if (existing.isNotEmpty) return existing;
    final open = await openForAssistant(assistantId, limit: pocketLimit);
    await state.writePocket(assistantId, [for (final t in open) t.id]);
    return open;
  }

  Future<void> consumePocket(String assistantId) =>
      state.writePocket(assistantId, const <String>[]);

  /// `choose_thoughts`: replace the pocket for the next free session.
  Future<List<ThoughtEntry>> setPocket({
    required String assistantId,
    required List<String> thoughtIds,
  }) async {
    final ids = thoughtIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (ids.length > pocketLimit) {
      throw const ThoughtValidationException('口袋最多 3 条');
    }
    final entries = <ThoughtEntry>[];
    for (final id in ids) {
      final entry = await get(id, assistantId);
      if (entry == null) throw ThoughtNotFoundException(id);
      if (entry.status != ThoughtStatus.open) {
        throw const ThoughtValidationException('只能把 open 念头放进口袋');
      }
      entries.add(entry);
    }
    await state.writePocket(assistantId, ids);
    return entries;
  }

  Future<void> _removeFromPocket(String assistantId, String thoughtId) async {
    final ids = await state.readPocket(assistantId);
    if (!ids.contains(thoughtId)) return;
    await state.writePocket(
      assistantId,
      ids.where((id) => id != thoughtId).toList(growable: false),
    );
  }

  Future<void> _save(ThoughtEntry entry) => store.upsert(
    kind,
    entry.id,
    entry.toPayload(),
    ownerId: entry.assistantId,
  );

  static String _normalize(String text) =>
      text.trim().replaceAll(RegExp(r'\s+'), ' ');

  static Set<String> _tokens(String text) =>
      MemoryTokenizer.tokenize(text).toSet();

  static double _score(Set<String> a, Set<String> b) {
    if (a.isEmpty || b.isEmpty) return 0.0;
    final intersection = a.intersection(b).length;
    final union = a.union(b).length;
    return union == 0 ? 0.0 : intersection / union;
  }
}
