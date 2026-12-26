import 'dart:convert';
import 'dart:math' as math;

import '../../database/business_data.dart';
import '../../models/memory_entry.dart';
import '../../models/user_profile_field.dart';
import '../json_blob_store.dart';

class MemoryCreateDraft {
  const MemoryCreateDraft({
    required this.scope,
    this.assistantId,
    required this.type,
    required this.content,
    required this.source,
    this.relatedIds = const <String>[],
    this.migrationId,
  });

  final MemoryScope scope;
  final String? assistantId;
  final MemoryType type;
  final String content;
  final MemorySource source;
  final List<String> relatedIds;
  final String? migrationId;
}

class UserProfileAccessRevoked implements Exception {
  const UserProfileAccessRevoked();
}

class MemoryCreateManyResult {
  const MemoryCreateManyResult({required this.created, required this.skipped});

  final int created;
  final int skipped;
}

/// Write-path entry point for memory system V1 (§13.4).
///
/// Every mutation is a full-table read-modify-write through
/// [BusinessPreferences] → [BusinessRepository.synchronizeEntities], so
/// payload and derived typed columns stay in the same transaction.
class MemoryRepository extends JsonBlobStore<MemoryEntry> {
  MemoryRepository(super.preferences);

  // Share the copy transaction's lock, including across repository instances.
  @override
  Future<R> runExclusive<R>(Future<R> Function() operation) =>
      preferences.runExclusiveMutation(operation);

  static final String _memoriesKey = BusinessEntityKind.memoryEntry.sourceKey;
  static final String _profileKey =
      BusinessEntityKind.userProfileField.sourceKey;
  static final String _assistantsKey = BusinessEntityKind.assistant.sourceKey;

  @override
  String get storageKey => _memoriesKey;

  @override
  MemoryEntry decodeItem(Map<String, dynamic> json) =>
      MemoryEntry.fromPayload(json);

  @override
  Map<String, dynamic> encodeItem(MemoryEntry item) => item.toPayload();

  Future<MemoryEntry> create({
    required MemoryScope scope,
    String? assistantId,
    required MemoryType type,
    required String content,
    required MemorySource source,
    List<String> relatedIds = const [],
    double valence = 0.0,
    double arousal = 0.3,
    double importance = 0.0,
    bool affectKnown = false,
    bool pinned = false,
  }) {
    return runExclusive(() async {
      _validateScope(scope, assistantId);
      _validateTypeScope(type, scope);
      final all = await readAll();
      final taken = {for (final entry in all) entry.id};
      final id = _newUniqueId(taken);
      final now = DateTime.now().toUtc();
      final entry = MemoryEntry(
        id: id,
        scope: scope,
        assistantId: assistantId,
        type: type,
        status: MemoryStatus.active,
        content: content,
        source: source,
        relatedIds: List<String>.of(relatedIds),
        valence: valence.clamp(-1.0, 1.0).toDouble(),
        arousal: arousal.clamp(0.0, 1.0).toDouble(),
        importance: importance.clamp(0.0, 1.0).toDouble(),
        affectKnown: affectKnown,
        pinned: pinned,
        createdAt: now,
        updatedAt: now,
      );
      all.add(entry);
      await writeAll(all);
      return entry;
    });
  }

  /// Creates a deduplicated batch in one read-modify-write transaction.
  ///
  /// Exact scope/content duplicates are skipped. When a skipped draft carries
  /// a [MemoryCreateDraft.migrationId], the receipt is attached to the existing
  /// entry so future migration attempts can skip model conversion as well.
  Future<MemoryCreateManyResult> createMany(List<MemoryCreateDraft> drafts) {
    if (drafts.isEmpty) {
      return Future.value(const MemoryCreateManyResult(created: 0, skipped: 0));
    }
    return runExclusive(() async {
      for (final draft in drafts) {
        _validateScope(draft.scope, draft.assistantId);
        _validateTypeScope(draft.type, draft.scope);
        if (draft.migrationId != null && draft.migrationId!.trim().isEmpty) {
          throw ArgumentError.value(
            draft.migrationId,
            'migrationId',
            'Must not be empty',
          );
        }
      }

      final all = await readAll();
      final takenIds = {for (final entry in all) entry.id};
      final knownMigrationIds = <String>{
        for (final entry in all) ...entry.migrationIds,
      };
      final contentIndexes = <String, int>{};
      for (var i = 0; i < all.length; i++) {
        contentIndexes.putIfAbsent(
          _contentKey(all[i].scope, all[i].assistantId, all[i].content),
          () => i,
        );
      }

      final now = DateTime.now().toUtc();
      var created = 0;
      var skipped = 0;
      var changed = false;
      for (final draft in drafts) {
        final migrationId = draft.migrationId;
        if (migrationId != null && knownMigrationIds.contains(migrationId)) {
          skipped++;
          continue;
        }

        final contentKey = _contentKey(
          draft.scope,
          draft.assistantId,
          draft.content,
        );
        final existingIndex = contentIndexes[contentKey];
        if (existingIndex != null) {
          skipped++;
          if (migrationId != null) {
            final existing = all[existingIndex];
            all[existingIndex] = existing.copyWith(
              migrationIds: [...existing.migrationIds, migrationId],
            );
            knownMigrationIds.add(migrationId);
            changed = true;
          }
          continue;
        }

        final id = _newUniqueId(takenIds);
        takenIds.add(id);
        final entry = MemoryEntry(
          id: id,
          scope: draft.scope,
          assistantId: draft.assistantId,
          type: draft.type,
          status: MemoryStatus.active,
          content: draft.content,
          source: draft.source,
          relatedIds: List<String>.of(draft.relatedIds),
          migrationIds: migrationId == null
              ? const <String>[]
              : <String>[migrationId],
          createdAt: now,
          updatedAt: now,
        );
        all.add(entry);
        contentIndexes[contentKey] = all.length - 1;
        if (migrationId != null) knownMigrationIds.add(migrationId);
        created++;
        changed = true;
      }

      if (changed) await writeAll(all);
      return MemoryCreateManyResult(created: created, skipped: skipped);
    });
  }

  Future<MemoryEntry?> updateContent(
    String id,
    String content, {
    double? valence,
    double? arousal,
    double? importance,
    bool? affectKnown,
    bool? pinned,
  }) {
    return runExclusive(() async {
      final all = await readAll();
      final index = all.indexWhere((entry) => entry.id == id);
      if (index == -1) return null;
      final updated = all[index].copyWith(
        content: content,
        valence: valence,
        arousal: arousal,
        importance: importance,
        affectKnown: affectKnown,
        pinned: pinned,
        updatedAt: DateTime.now().toUtc(),
      );
      all[index] = updated;
      await writeAll(all);
      return updated;
    });
  }

  Future<MemoryEntry?> updateType(String id, MemoryType type) {
    return runExclusive(() async {
      final all = await readAll();
      final index = all.indexWhere((entry) => entry.id == id);
      if (index == -1) return null;
      final updated = all[index].copyWith(
        type: type,
        updatedAt: DateTime.now().toUtc(),
      );
      all[index] = updated;
      await writeAll(all);
      return updated;
    });
  }

  /// Move an entry between global and an assistant scope (§14.2 scope badge).
  Future<MemoryEntry?> updateScope(
    String id, {
    required MemoryScope scope,
    String? assistantId,
  }) {
    return runExclusive(() async {
      final current = await readAll();
      final currentIndex = current.indexWhere((entry) => entry.id == id);
      if (currentIndex == -1) return null;
      if (current[currentIndex].type == MemoryType.experience &&
          scope != MemoryScope.assistant) {
        throw ArgumentError('experience memories must stay assistant-scoped');
      }
      if (scope == MemoryScope.global && assistantId != null) {
        throw ArgumentError.value(
          assistantId,
          'assistantId',
          'Must be null when scope is global',
        );
      }
      if (scope == MemoryScope.assistant &&
          (assistantId == null || assistantId.isEmpty)) {
        throw ArgumentError.value(
          assistantId,
          'assistantId',
          'Required when scope is assistant',
        );
      }
      final all = await readAll();
      final index = all.indexWhere((entry) => entry.id == id);
      if (index == -1) return null;
      final updated = all[index].copyWith(
        scope: scope,
        assistantId: assistantId,
        clearAssistantId: scope == MemoryScope.global,
        updatedAt: DateTime.now().toUtc(),
      );
      all[index] = updated;
      await writeAll(all);
      return updated;
    });
  }

  /// Soft-delete (model `memory_delete` / CONFLICT). Also strips reverse
  /// `relatedIds` references from every other entry in the same write (D-25).
  Future<bool> archive(String id, {String reason = 'archived'}) {
    return runExclusive(() async {
      final all = await readAll();
      final index = all.indexWhere((entry) => entry.id == id);
      if (index == -1) return false;
      if (all[index].status == MemoryStatus.archived) {
        _stripReverseRelatedIds(all, id);
        await writeAll(all);
        return true;
      }
      all[index] = all[index].copyWith(
        status: MemoryStatus.archived,
        archiveReason: reason,
        updatedAt: DateTime.now().toUtc(),
      );
      _stripReverseRelatedIds(all, id);
      await writeAll(all);
      return true;
    });
  }

  Future<bool> restore(String id) {
    return runExclusive(() async {
      final all = await readAll();
      final index = all.indexWhere((entry) => entry.id == id);
      if (index == -1) return false;
      if (all[index].status == MemoryStatus.active &&
          all[index].archiveReason == null) {
        return true;
      }
      all[index] = all[index].copyWith(
        status: MemoryStatus.active,
        strength: 1.0,
        lastDecayAt: null,
        clearLastDecayAt: true,
        clearArchiveReason: true,
        updatedAt: DateTime.now().toUtc(),
      );
      await writeAll(all);
      return true;
    });
  }

  /// Explicit reinforcement (model `memory_reinforce` or the top hit of a
  /// read-only search): raises strength and revives a cold entry.
  Future<MemoryEntry?> reinforce(String id, {double delta = 0.1}) {
    return runExclusive(() async {
      final all = await readAll();
      final index = all.indexWhere((entry) => entry.id == id);
      if (index == -1) return null;
      final entry = all[index];
      if (entry.status == MemoryStatus.archived) return null;
      final now = DateTime.now().toUtc();
      final next = entry.copyWith(
        strength: (entry.strength + delta).clamp(0.0, 1.0).toDouble(),
        status: MemoryStatus.active,
        clearArchiveReason: true,
        lastDecayAt: now,
        updatedAt: now,
      );
      all[index] = next;
      await writeAll(all);
      return next;
    });
  }

  /// Daily Tide v2 decay. `identity`/`instruction`/pinned entries are exempt.
  /// Strength decays as `exp(-days / tau)` with
  /// `tau = 30 * (1 + 0.5*max(0,-V)) * (1 + 0.3*A) * (1 + I)`; entries older
  /// than 7 days below 0.3 are archived, below 0.5 become cold. Valence and
  /// arousal are deliberately left alone (no nightly affect drift).
  Future<Map<String, int>> settle({DateTime? now}) {
    return runExclusive(() async {
      final stamp = (now ?? DateTime.now()).toUtc();
      final all = await readAll();
      var updated = 0;
      var cold = 0;
      var archived = 0;
      for (var i = 0; i < all.length; i++) {
        final entry = all[i];
        if (entry.status == MemoryStatus.archived) continue;
        if (entry.pinned ||
            entry.type == MemoryType.identity ||
            entry.type == MemoryType.instruction) {
          continue;
        }
        final from = entry.lastDecayAt ?? entry.createdAt;
        final decayDays = stamp.difference(from).inSeconds / 86400.0;
        if (decayDays <= 0) continue;
        final ageDays = stamp.difference(entry.createdAt).inSeconds / 86400.0;
        final tau =
            30.0 *
            (1 + 0.5 * math.max(0.0, -entry.valence)) *
            (1 + 0.3 * entry.arousal) *
            (1 + entry.importance);
        final nextStrength =
            (entry.strength * math.exp(-decayDays / math.max(tau, 1.0)))
                .clamp(0.0, 1.0)
                .toDouble();
        var nextStatus = MemoryStatus.active;
        String? nextReason;
        if (ageDays >= 7 && nextStrength < 0.3) {
          nextStatus = MemoryStatus.archived;
          nextReason = 'forgetting:strength<0.3';
          archived++;
        } else if (nextStrength < 0.5) {
          nextStatus = MemoryStatus.cold;
          cold++;
        }
        all[i] = entry.copyWith(
          strength: nextStrength,
          status: nextStatus,
          archiveReason: nextReason,
          clearArchiveReason: nextStatus != MemoryStatus.archived,
          lastDecayAt: stamp,
        );
        updated++;
      }
      if (updated > 0) await writeAll(all);
      return {'updated': updated, 'cold': cold, 'archived': archived};
    });
  }

  /// Hard-delete (UI only). Also strips reverse `relatedIds` in the same
  /// write (D-25).
  Future<bool> hardDelete(String id) {
    return runExclusive(() async {
      final all = await readAll();
      final before = all.length;
      all.removeWhere((entry) => entry.id == id);
      if (all.length == before) return false;
      _stripReverseRelatedIds(all, id);
      await writeAll(all);
      return true;
    });
  }

  Future<int> hardDeleteMany(List<String> ids) {
    return runExclusive(() async {
      if (ids.isEmpty) return 0;
      final remove = ids.toSet();
      final all = await readAll();
      final before = all.length;
      all.removeWhere((entry) => remove.contains(entry.id));
      final deleted = before - all.length;
      if (deleted == 0) return 0;
      for (final id in remove) {
        _stripReverseRelatedIds(all, id);
      }
      await writeAll(all);
      return deleted;
    });
  }

  /// Idempotent bidirectional `relatedIds` link (D-25).
  ///
  /// Deliberately leaves `updatedAt` alone: `relatedIds` never reaches the
  /// injected block (§7.2), so bumping the entry date here would change the
  /// snapshot hash and force a pointless full re-injection.
  Future<void> linkBidirectional(String a, String b) {
    return runExclusive(() async {
      if (a == b) return;
      final all = await readAll();
      final indexA = all.indexWhere((entry) => entry.id == a);
      final indexB = all.indexWhere((entry) => entry.id == b);
      if (indexA == -1 || indexB == -1) return;

      var changed = false;
      final entryA = all[indexA];
      final entryB = all[indexB];
      if (!entryA.relatedIds.contains(b)) {
        all[indexA] = entryA.copyWith(relatedIds: [...entryA.relatedIds, b]);
        changed = true;
      }
      if (!entryB.relatedIds.contains(a)) {
        all[indexB] = entryB.copyWith(relatedIds: [...entryB.relatedIds, a]);
        changed = true;
      }
      if (changed) await writeAll(all);
    });
  }

  /// Hard-deletes assistant-scoped entries whose assistant no longer exists,
  /// cleaning reverse `relatedIds` in the same write.
  Future<int> deleteOrphanAssistantMemories() {
    return runExclusive(() async {
      final assistantIds = await _readAssistantIds();
      final all = await readAll();
      final orphanIds = <String>{
        for (final entry in all)
          if (entry.scope == MemoryScope.assistant &&
              (entry.assistantId == null ||
                  !assistantIds.contains(entry.assistantId)))
            entry.id,
      };
      if (orphanIds.isEmpty) return 0;
      all.removeWhere((entry) => orphanIds.contains(entry.id));
      for (final id in orphanIds) {
        _stripReverseRelatedIds(all, id);
      }
      await writeAll(all);
      return orphanIds.length;
    });
  }

  Future<void> putProfileField(
    String key,
    String value,
    MemorySource source, {
    bool Function()? canWrite,
  }) {
    return runExclusive(() async {
      _checkProfileAccess(canWrite);
      if (!UserProfileField.isValidKey(key)) {
        throw ArgumentError.value(key, 'key', 'Invalid profile field key');
      }
      final trimmed = value.trim();
      if (trimmed.isEmpty) {
        throw ArgumentError.value(
          value,
          'value',
          'Empty value clears a field; use removeProfileField',
        );
      }
      final fields = await _readProfileFields();
      final index = fields.indexWhere((field) => field.key == key);
      final next = UserProfileField(
        key: key,
        value: trimmed,
        source: source,
        updatedAt: DateTime.now().toUtc(),
      );
      if (index == -1) {
        fields.add(next);
      } else {
        fields[index] = next;
      }
      _checkProfileAccess(canWrite);
      await _writeProfileFields(fields);
    });
  }

  Future<bool> removeProfileField(String key, {bool Function()? canWrite}) {
    return runExclusive(() async {
      _checkProfileAccess(canWrite);
      final fields = await _readProfileFields();
      final before = fields.length;
      fields.removeWhere((field) => field.key == key);
      _checkProfileAccess(canWrite);
      if (fields.length == before) return false;
      await _writeProfileFields(fields);
      return true;
    });
  }

  static void _checkProfileAccess(bool Function()? canWrite) {
    if (canWrite?.call() == false) throw const UserProfileAccessRevoked();
  }

  /// `experience` is an assistant's own life memory; it is always
  /// assistant-scoped. User memories may be global or assistant-scoped.
  static void _validateTypeScope(MemoryType type, MemoryScope scope) {
    if (type == MemoryType.experience && scope != MemoryScope.assistant) {
      throw ArgumentError('experience memories must be assistant-scoped');
    }
  }

  static void _validateScope(MemoryScope scope, String? assistantId) {
    if (scope == MemoryScope.global && assistantId != null) {
      throw ArgumentError.value(
        assistantId,
        'assistantId',
        'Must be null when scope is global',
      );
    }
    if (scope == MemoryScope.assistant &&
        (assistantId == null || assistantId.isEmpty)) {
      throw ArgumentError.value(
        assistantId,
        'assistantId',
        'Required when scope is assistant',
      );
    }
  }

  static String _newUniqueId(Set<String> taken) {
    var id = MemoryEntry.newId();
    // Random ids collide occasionally; retry rather than fail the write.
    for (var attempt = 0; taken.contains(id) && attempt < 16; attempt++) {
      id = MemoryEntry.newId();
    }
    if (taken.contains(id)) throw StateError('memory_id_collision');
    return id;
  }

  static String _contentKey(
    MemoryScope scope,
    String? assistantId,
    String content,
  ) {
    return '${MemoryEntry.scopeToString(scope)}\u0000${assistantId ?? ''}\u0000'
        '${MemoryEntry.normalizeContent(content)}';
  }

  static void _stripReverseRelatedIds(List<MemoryEntry> all, String targetId) {
    for (var i = 0; i < all.length; i++) {
      final entry = all[i];
      if (!entry.relatedIds.contains(targetId)) continue;
      all[i] = entry.copyWith(
        relatedIds: entry.relatedIds
            .where((id) => id != targetId)
            .toList(growable: false),
      );
    }
  }

  Future<Set<String>> _readAssistantIds() async {
    await preferences.load();
    final raw = preferences.getString(_assistantsKey);
    if (raw == null || raw.isEmpty) return const <String>{};
    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      return {
        for (final item in decoded)
          if (item is Map && item['id'] is String) item['id'] as String,
      };
    } catch (_) {
      throw StateError('json_blob_store_corrupt:$_assistantsKey');
    }
  }

  Future<List<UserProfileField>> _readProfileFields() async {
    await preferences.load();
    final raw = preferences.getString(_profileKey);
    if (raw == null || raw.isEmpty) return <UserProfileField>[];
    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      return [
        for (final item in decoded)
          UserProfileField.fromPayload((item as Map).cast<String, dynamic>()),
      ];
    } catch (_) {
      throw StateError('json_blob_store_corrupt:$_profileKey');
    }
  }

  Future<void> _writeProfileFields(List<UserProfileField> fields) {
    return preferences.setString(
      _profileKey,
      jsonEncode(fields.map((field) => field.toPayload()).toList()),
    );
  }
}
