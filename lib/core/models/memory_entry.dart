import 'dart:math';

enum MemoryScope { global, assistant }

enum MemoryType {
  identity,
  workflow,
  voice,
  instruction,
  experience;

  /// User-facing memory categories. `experience` belongs to an assistant's
  /// own life (free time, resolved thoughts) and is never a user memory type.
  static const List<MemoryType> userTypes = <MemoryType>[
    identity,
    workflow,
    voice,
    instruction,
  ];

  bool get isSelf => this == MemoryType.experience;
}

enum MemoryStatus { active, cold, archived }

enum MemorySource {
  manual,
  tool,
  extracted,
  distilled,
  offline,
  thought,
  legacy,
}

class MemoryEntry {
  final String id;
  final MemoryScope scope;
  final String? assistantId;
  final MemoryType type;
  final MemoryStatus status;
  final String content;
  final MemorySource source;
  final List<String> relatedIds;
  final List<String> migrationIds;

  /// Affective metadata (Tide memory v2). Unknown values stay at the neutral
  /// defaults rather than being invented.
  final double valence;
  final double arousal;
  final double importance;
  final bool affectKnown;

  /// Lived strength in 0..1, decayed by the daily maintenance pass.
  final double strength;
  final DateTime? lastDecayAt;
  final String? archiveReason;
  final bool pinned;
  final DateTime createdAt;
  final DateTime updatedAt;

  const MemoryEntry({
    required this.id,
    required this.scope,
    this.assistantId,
    required this.type,
    this.status = MemoryStatus.active,
    required this.content,
    this.source = MemorySource.manual,
    this.relatedIds = const <String>[],
    this.migrationIds = const <String>[],
    this.valence = 0.0,
    this.arousal = 0.3,
    this.importance = 0.0,
    this.affectKnown = false,
    this.strength = 1.0,
    this.lastDecayAt,
    this.archiveReason,
    this.pinned = false,
    required this.createdAt,
    required this.updatedAt,
  });

  /// True for active and cold entries: both still take part in injection.
  bool get isVisible => status != MemoryStatus.archived;

  MemoryEntry copyWith({
    String? id,
    MemoryScope? scope,
    String? assistantId,
    MemoryType? type,
    MemoryStatus? status,
    String? content,
    MemorySource? source,
    List<String>? relatedIds,
    List<String>? migrationIds,
    double? valence,
    double? arousal,
    double? importance,
    bool? affectKnown,
    double? strength,
    DateTime? lastDecayAt,
    String? archiveReason,
    bool? pinned,
    DateTime? createdAt,
    DateTime? updatedAt,
    bool clearAssistantId = false,
    bool clearLastDecayAt = false,
    bool clearArchiveReason = false,
  }) => MemoryEntry(
    id: id ?? this.id,
    scope: scope ?? this.scope,
    assistantId: clearAssistantId ? null : (assistantId ?? this.assistantId),
    type: type ?? this.type,
    status: status ?? this.status,
    content: content ?? this.content,
    source: source ?? this.source,
    relatedIds: relatedIds ?? this.relatedIds,
    migrationIds: migrationIds ?? this.migrationIds,
    valence: valence ?? this.valence,
    arousal: arousal ?? this.arousal,
    importance: importance ?? this.importance,
    affectKnown: affectKnown ?? this.affectKnown,
    strength: strength ?? this.strength,
    lastDecayAt: clearLastDecayAt ? null : (lastDecayAt ?? this.lastDecayAt),
    archiveReason: clearArchiveReason
        ? null
        : (archiveReason ?? this.archiveReason),
    pinned: pinned ?? this.pinned,
    createdAt: createdAt ?? this.createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  Map<String, dynamic> toPayload() => {
    'id': id,
    'scope': scopeToString(scope),
    'assistantId': assistantId,
    'type': typeToString(type),
    'status': statusToString(status),
    'content': content,
    'source': sourceToString(source),
    'relatedIds': relatedIds,
    if (migrationIds.isNotEmpty) 'migrationIds': migrationIds,
    'valence': valence,
    'arousal': arousal,
    'importance': importance,
    'affectKnown': affectKnown,
    'strength': strength,
    if (lastDecayAt != null) 'lastDecayAt': lastDecayAt!.microsecondsSinceEpoch,
    if (archiveReason != null) 'archiveReason': archiveReason,
    'pinned': pinned,
    'createdAt': createdAt.microsecondsSinceEpoch,
    'updatedAt': updatedAt.microsecondsSinceEpoch,
  };

  static MemoryEntry fromPayload(Map<String, dynamic> json) {
    final scope = scopeFromString(json['scope'] as String);
    final lastDecayRaw = json['lastDecayAt'];
    final archiveRaw = json['archiveReason'];
    return MemoryEntry(
      id: json['id'] as String,
      scope: scope,
      assistantId: json['assistantId'] as String?,
      type: typeFromString(json['type'] as String),
      status: statusFromString((json['status'] as String?) ?? 'active'),
      content: json['content'] as String,
      source: sourceFromString((json['source'] as String?) ?? 'manual'),
      relatedIds:
          (json['relatedIds'] as List?)?.cast<String>() ?? const <String>[],
      migrationIds:
          (json['migrationIds'] as List?)?.cast<String>() ?? const <String>[],
      valence: _number(json['valence'], 0.0),
      arousal: _number(json['arousal'], 0.3),
      importance: _number(json['importance'], 0.0),
      affectKnown: json['affectKnown'] == true,
      strength: _number(json['strength'], 1.0),
      lastDecayAt: lastDecayRaw is num
          ? DateTime.fromMicrosecondsSinceEpoch(lastDecayRaw.toInt())
          : null,
      archiveReason: archiveRaw is String ? archiveRaw : null,
      pinned: json['pinned'] == true,
      createdAt: DateTime.fromMicrosecondsSinceEpoch(
        (json['createdAt'] as num).toInt(),
      ),
      updatedAt: DateTime.fromMicrosecondsSinceEpoch(
        (json['updatedAt'] as num).toInt(),
      ),
    );
  }

  static double _number(Object? value, double fallback) {
    if (value is num) return value.toDouble();
    return fallback;
  }

  /// Trim, collapse every whitespace run to a single space, then lowercase.
  static String normalizeContent(String content) {
    return content.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
  }

  /// Alphabet: `0123456789abcdef` (8 hex chars after `mem_`).
  static String newId([Random? random]) {
    final rng = random ?? Random.secure();
    const alphabet = '0123456789abcdef';
    final buf = StringBuffer('mem_');
    for (var i = 0; i < 8; i++) {
      buf.write(alphabet[rng.nextInt(alphabet.length)]);
    }
    return buf.toString();
  }

  static String scopeToString(MemoryScope scope) {
    switch (scope) {
      case MemoryScope.global:
        return 'global';
      case MemoryScope.assistant:
        return 'assistant';
    }
  }

  static MemoryScope scopeFromString(String value) {
    switch (value) {
      case 'global':
        return MemoryScope.global;
      case 'assistant':
        return MemoryScope.assistant;
      default:
        throw FormatException('Unknown MemoryScope: $value');
    }
  }

  static String typeToString(MemoryType type) {
    switch (type) {
      case MemoryType.identity:
        return 'identity';
      case MemoryType.workflow:
        return 'workflow';
      case MemoryType.voice:
        return 'voice';
      case MemoryType.instruction:
        return 'instruction';
      case MemoryType.experience:
        return 'experience';
    }
  }

  static MemoryType typeFromString(String value) {
    switch (value) {
      case 'identity':
        return MemoryType.identity;
      case 'workflow':
        return MemoryType.workflow;
      case 'voice':
        return MemoryType.voice;
      case 'instruction':
        return MemoryType.instruction;
      case 'experience':
        return MemoryType.experience;
      default:
        throw FormatException('Unknown MemoryType: $value');
    }
  }

  static String statusToString(MemoryStatus status) {
    switch (status) {
      case MemoryStatus.active:
        return 'active';
      case MemoryStatus.cold:
        return 'cold';
      case MemoryStatus.archived:
        return 'archived';
    }
  }

  static MemoryStatus statusFromString(String value) {
    switch (value) {
      case 'active':
        return MemoryStatus.active;
      case 'cold':
        return MemoryStatus.cold;
      case 'archived':
        return MemoryStatus.archived;
      default:
        throw FormatException('Unknown MemoryStatus: $value');
    }
  }

  static String sourceToString(MemorySource source) {
    switch (source) {
      case MemorySource.manual:
        return 'manual';
      case MemorySource.tool:
        return 'tool';
      case MemorySource.extracted:
        return 'extracted';
      case MemorySource.distilled:
        return 'distilled';
      case MemorySource.offline:
        return 'offline';
      case MemorySource.thought:
        return 'thought';
      case MemorySource.legacy:
        return 'legacy';
    }
  }

  static MemorySource sourceFromString(String value) {
    switch (value) {
      case 'manual':
        return MemorySource.manual;
      case 'tool':
        return MemorySource.tool;
      case 'extracted':
        return MemorySource.extracted;
      case 'distilled':
        return MemorySource.distilled;
      case 'offline':
        return MemorySource.offline;
      case 'thought':
        return MemorySource.thought;
      case 'legacy':
        return MemorySource.legacy;
      default:
        throw FormatException('Unknown MemorySource: $value');
    }
  }
}
