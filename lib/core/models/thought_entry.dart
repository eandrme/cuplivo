import 'dart:math';

enum ThoughtStatus { open, resolved, shelved, dropped }

/// Tide's thought system, stored per assistant in `extension_entity_rows`
/// (`kind = 'thought'`, `owner_id = assistantId`).
class ThoughtEntry {
  final String id;
  final String assistantId;
  final String content;
  final ThoughtStatus status;

  /// Affective metadata. Unknown affect stays at neutral values.
  final double valence;
  final double arousal;
  final bool affectKnown;
  final double importance;

  /// chat / offline / manual / nightly / unknown.
  final String source;

  final String? originMemoryId;
  final String? originUtteranceId;
  final String? resolution;
  final String? resolvedMemoryId;
  final DateTime? nextReviewAt;
  final int reviewCount;
  final DateTime? shelvedUntil;
  final int shelveCount;
  final DateTime? archivedAt;
  final String? archiveReason;
  final DateTime createdAt;
  final DateTime updatedAt;

  const ThoughtEntry({
    required this.id,
    required this.assistantId,
    required this.content,
    required this.status,
    this.valence = 0.0,
    this.arousal = 0.3,
    this.affectKnown = false,
    this.importance = 0.5,
    this.source = 'unknown',
    this.originMemoryId,
    this.originUtteranceId,
    this.resolution,
    this.resolvedMemoryId,
    this.nextReviewAt,
    this.reviewCount = 0,
    this.shelvedUntil,
    this.shelveCount = 0,
    this.archivedAt,
    this.archiveReason,
    required this.createdAt,
    required this.updatedAt,
  });

  bool get isOpen => status == ThoughtStatus.open;

  ThoughtEntry copyWith({
    String? content,
    ThoughtStatus? status,
    double? valence,
    double? arousal,
    bool? affectKnown,
    double? importance,
    String? source,
    String? originMemoryId,
    String? originUtteranceId,
    String? resolution,
    String? resolvedMemoryId,
    DateTime? nextReviewAt,
    int? reviewCount,
    DateTime? shelvedUntil,
    int? shelveCount,
    DateTime? archivedAt,
    String? archiveReason,
    DateTime? updatedAt,
    bool clearResolution = false,
    bool clearResolvedMemoryId = false,
    bool clearShelvedUntil = false,
    bool clearArchivedAt = false,
    bool clearArchiveReason = false,
  }) => ThoughtEntry(
    id: id,
    assistantId: assistantId,
    content: content ?? this.content,
    status: status ?? this.status,
    valence: valence ?? this.valence,
    arousal: arousal ?? this.arousal,
    affectKnown: affectKnown ?? this.affectKnown,
    importance: importance ?? this.importance,
    source: source ?? this.source,
    originMemoryId: originMemoryId ?? this.originMemoryId,
    originUtteranceId: originUtteranceId ?? this.originUtteranceId,
    resolution: clearResolution ? null : (resolution ?? this.resolution),
    resolvedMemoryId: clearResolvedMemoryId
        ? null
        : (resolvedMemoryId ?? this.resolvedMemoryId),
    nextReviewAt: nextReviewAt ?? this.nextReviewAt,
    reviewCount: reviewCount ?? this.reviewCount,
    shelvedUntil: clearShelvedUntil
        ? null
        : (shelvedUntil ?? this.shelvedUntil),
    shelveCount: shelveCount ?? this.shelveCount,
    archivedAt: clearArchivedAt ? null : (archivedAt ?? this.archivedAt),
    archiveReason: clearArchiveReason
        ? null
        : (archiveReason ?? this.archiveReason),
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  Map<String, dynamic> toPayload() => {
    'id': id,
    'content': content,
    'status': statusToString(status),
    'valence': valence,
    'arousal': arousal,
    'affectKnown': affectKnown,
    'importance': importance,
    'source': source,
    if (originMemoryId != null) 'originMemoryId': originMemoryId,
    if (originUtteranceId != null) 'originUtteranceId': originUtteranceId,
    if (resolution != null) 'resolution': resolution,
    if (resolvedMemoryId != null) 'resolvedMemoryId': resolvedMemoryId,
    if (nextReviewAt != null)
      'nextReviewAt': nextReviewAt!.microsecondsSinceEpoch,
    'reviewCount': reviewCount,
    if (shelvedUntil != null)
      'shelvedUntil': shelvedUntil!.microsecondsSinceEpoch,
    'shelveCount': shelveCount,
    if (archivedAt != null) 'archivedAt': archivedAt!.microsecondsSinceEpoch,
    if (archiveReason != null) 'archiveReason': archiveReason,
    'createdAt': createdAt.microsecondsSinceEpoch,
    'updatedAt': updatedAt.microsecondsSinceEpoch,
  };

  static ThoughtEntry fromPayload(
    Map<String, dynamic> json, {
    required String assistantId,
  }) {
    return ThoughtEntry(
      id: json['id'] as String,
      assistantId: assistantId,
      content: json['content'] as String,
      status: statusFromString((json['status'] as String?) ?? 'open'),
      valence: _number(json['valence'], 0.0),
      arousal: _number(json['arousal'], 0.3),
      affectKnown: json['affectKnown'] == true,
      importance: _number(json['importance'], 0.5),
      source: (json['source'] as String?) ?? 'unknown',
      originMemoryId: json['originMemoryId'] as String?,
      originUtteranceId: json['originUtteranceId'] as String?,
      resolution: json['resolution'] as String?,
      resolvedMemoryId: json['resolvedMemoryId'] as String?,
      nextReviewAt: _optDate(json['nextReviewAt']),
      reviewCount: _int(json['reviewCount'], 0),
      shelvedUntil: _optDate(json['shelvedUntil']),
      shelveCount: _int(json['shelveCount'], 0),
      archivedAt: _optDate(json['archivedAt']),
      archiveReason: json['archiveReason'] as String?,
      createdAt: _date(json['createdAt']),
      updatedAt: _date(json['updatedAt'], fallback: _date(json['createdAt'])),
    );
  }

  static double _number(Object? value, double fallback) =>
      value is num ? value.toDouble() : fallback;

  static int _int(Object? value, int fallback) =>
      value is num ? value.toInt() : fallback;

  static DateTime? _optDate(Object? value) =>
      value is num ? DateTime.fromMicrosecondsSinceEpoch(value.toInt()) : null;

  static DateTime _date(Object? value, {DateTime? fallback}) {
    if (value is num) return DateTime.fromMicrosecondsSinceEpoch(value.toInt());
    return fallback ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  }

  static String newId([Random? random]) {
    final rng = random ?? Random.secure();
    const alphabet = '0123456789abcdef';
    final buf = StringBuffer('th_');
    for (var i = 0; i < 12; i++) {
      buf.write(alphabet[rng.nextInt(alphabet.length)]);
    }
    return buf.toString();
  }

  static String statusToString(ThoughtStatus status) {
    switch (status) {
      case ThoughtStatus.open:
        return 'open';
      case ThoughtStatus.resolved:
        return 'resolved';
      case ThoughtStatus.shelved:
        return 'shelved';
      case ThoughtStatus.dropped:
        return 'dropped';
    }
  }

  static ThoughtStatus statusFromString(String value) {
    switch (value) {
      case 'open':
        return ThoughtStatus.open;
      case 'resolved':
        return ThoughtStatus.resolved;
      case 'shelved':
        return ThoughtStatus.shelved;
      case 'dropped':
        return ThoughtStatus.dropped;
      default:
        throw FormatException('Unknown ThoughtStatus: $value');
    }
  }
}
