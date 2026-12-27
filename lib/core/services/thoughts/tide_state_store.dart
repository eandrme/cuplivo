import '../../database/extension_entity_store.dart';

/// Small device-local JSON state used by Tide's local runtime (thought pocket,
/// free-time counters, scheduled self-wake). It lives in the generic
/// `extension_entity_rows` table and deliberately does not touch sync/backup:
/// it is disposable scheduling state, not user data.
class TideStateStore {
  TideStateStore(this._store);

  static const String kind = 'tideState';

  final ExtensionEntityStore _store;

  Future<Map<String, dynamic>> read(String id) async {
    final row = await _store.get(kind, id);
    return row?.payload ?? <String, dynamic>{};
  }

  Future<void> write(String id, Map<String, dynamic> payload) =>
      _store.upsert(kind, id, payload);

  Future<void> delete(String id) => _store.delete(kind, id);

  // —— Thought pocket (per assistant) ——

  static String pocketKey(String assistantId) => 'pocket:$assistantId';

  Future<List<String>> readPocket(String assistantId) async {
    final data = await read(pocketKey(assistantId));
    final raw = data['thoughtIds'];
    if (raw is! List) return const <String>[];
    return [
      for (final item in raw)
        if (item is String) item,
    ];
  }

  Future<void> writePocket(String assistantId, List<String> thoughtIds) {
    // Pocket is disposable: an empty list removes the row instead of keeping
    // an empty document around.
    if (thoughtIds.isEmpty) return delete(pocketKey(assistantId));
    return write(pocketKey(assistantId), {
      'thoughtIds': thoughtIds,
      'updatedAt': DateTime.now().toUtc().microsecondsSinceEpoch,
    });
  }

  // —— Daily free-time counter (global across assistants) ——

  static const String freeStatsKey = 'freeStats';

  Future<({String date, int count})> readFreeStats() async {
    final data = await read(freeStatsKey);
    return (
      date: data['date'] is String ? data['date'] as String : '',
      count: data['count'] is num ? (data['count'] as num).toInt() : 0,
    );
  }

  Future<void> writeFreeStats(String date, int count) =>
      write(freeStatsKey, {'date': date, 'count': count});

  static const String freeEnabledKey = 'freeEnabled';

  /// Free time is on by default; the Thoughts page's toggle is the only place
  /// it can be switched off without removing the feature.
  Future<bool> readFreeEnabled() async {
    final data = await read(freeEnabledKey);
    return data['enabled'] != false;
  }

  Future<void> writeFreeEnabled(bool enabled) =>
      write(freeEnabledKey, {'enabled': enabled});

  static const String freeLastKey = 'freeLast';

  Future<DateTime?> readLastFreeAt() async {
    final data = await read(freeLastKey);
    final value = data['at'];
    return value is num
        ? DateTime.fromMicrosecondsSinceEpoch(value.toInt(), isUtc: true)
        : null;
  }

  Future<void> writeLastFreeAt(DateTime at) =>
      write(freeLastKey, {'at': at.toUtc().microsecondsSinceEpoch});

  // —— Self-wake (per assistant) ——

  static String wakeKey(String assistantId) => 'wake:$assistantId';

  Future<({DateTime? at, String? reason})> readWake(String assistantId) async {
    final data = await read(wakeKey(assistantId));
    final at = data['at'];
    return (
      at: at is num
          ? DateTime.fromMicrosecondsSinceEpoch(at.toInt(), isUtc: true)
          : null,
      reason: data['reason'] is String ? data['reason'] as String : null,
    );
  }

  Future<void> writeWake(
    String assistantId, {
    required DateTime at,
    String? reason,
  }) => write(wakeKey(assistantId), {
    'at': at.toUtc().microsecondsSinceEpoch,
    if (reason != null && reason.isNotEmpty) 'reason': reason,
  });

  Future<void> clearWake(String assistantId) => delete(wakeKey(assistantId));

  // —— Last free-time activity digest (per assistant) ——

  static String digestKey(String assistantId) => 'digest:$assistantId';

  Future<String> readDigest(String assistantId) async {
    final data = await read(digestKey(assistantId));
    return data['text'] is String ? data['text'] as String : '';
  }

  Future<void> writeDigest(String assistantId, String text) {
    if (text.trim().isEmpty) return delete(digestKey(assistantId));
    return write(digestKey(assistantId), {
      'text': text,
      'at': DateTime.now().toUtc().microsecondsSinceEpoch,
    });
  }

  // —— Self-scheduled task results (per assistant) ——

  static String taskDigestKey(String assistantId) => 'taskDigest:$assistantId';

  Future<String> readTaskDigest(String assistantId) async {
    final data = await read(taskDigestKey(assistantId));
    final entries = data['entries'];
    if (entries is! List) return '';
    return [
      for (final entry in entries)
        if (entry is String && entry.trim().isNotEmpty) entry.trim(),
    ].join('\n\n');
  }

  Future<void> appendTaskDigest(String assistantId, String entry) async {
    final text = entry.trim();
    if (text.isEmpty) return;
    final data = await read(taskDigestKey(assistantId));
    final entries = <String>[
      if (data['entries'] is List)
        for (final old in data['entries'] as List)
          if (old is String && old.trim().isNotEmpty) old.trim(),
    ];
    entries.add(text);
    while (entries.length > 3) {
      entries.removeAt(0);
    }
    await write(taskDigestKey(assistantId), {'entries': entries});
  }

  // —— Last free-time run (per assistant, for the debug panel) ——

  static String lastFreeRunKey(String assistantId) =>
      'lastFreeRun:$assistantId';

  Future<Map<String, dynamic>> readLastFreeRun(String assistantId) async =>
      read(lastFreeRunKey(assistantId));

  Future<void> writeLastFreeRun(
    String assistantId,
    Map<String, dynamic> data,
  ) => write(lastFreeRunKey(assistantId), {
    ...data,
    'at': DateTime.now().toUtc().toIso8601String(),
  });

  // —— Daily maintenance marker (global) ——

  static const String settleDateKey = 'settleDate';

  Future<String> readSettleDate() async {
    final data = await read(settleDateKey);
    return data['date'] is String ? data['date'] as String : '';
  }

  Future<void> writeSettleDate(String date) =>
      write(settleDateKey, {'date': date});
}
