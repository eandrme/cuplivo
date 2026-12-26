import '../../models/assistant.dart';
import '../../models/memory_entry.dart';
import 'memory_prompts.dart';

/// One candidate extracted from a conversation window (§12.5).
class MemoryExtractedItem {
  const MemoryExtractedItem({
    required this.type,
    required this.content,
    this.scopeAttr,
    this.valence,
    this.arousal,
    this.importance,
    this.pinned = false,
  });

  final MemoryType type;
  final String content;

  /// Raw `scope` attribute from the model (`global` / `assistant`), if any.
  /// Only honoured when write policy is `toolDefault*` (§4.3 / §12.5).
  final String? scopeAttr;

  /// Tide v2 optional affect metadata. Null means the model did not supply it.
  final double? valence;
  final double? arousal;
  final double? importance;
  final bool pinned;
}

/// Extract parse outcome.
class MemoryExtractParseResult {
  const MemoryExtractParseResult._({required this.ok, required this.items});

  factory MemoryExtractParseResult.ok(List<MemoryExtractedItem> items) =>
      MemoryExtractParseResult._(ok: true, items: items);

  factory MemoryExtractParseResult.malformed() =>
      const MemoryExtractParseResult._(
        ok: false,
        items: <MemoryExtractedItem>[],
      );

  final bool ok;
  final List<MemoryExtractedItem> items;
}

/// Pure Extract helpers (§12.5).
abstract final class MemoryExtractor {
  MemoryExtractor._();

  static const int maxItems = 10;

  static final RegExp _extractedOpenRe = RegExp(
    r'<extracted\b',
    caseSensitive: false,
  );
  static final RegExp _itemRe = RegExp(
    r'<item\b([^>]*)>([\s\S]*?)</item>',
    caseSensitive: false,
  );
  static final RegExp _typeAttrRe = RegExp(
    r'''type\s*=\s*["'](identity|workflow|voice|instruction)["']''',
    caseSensitive: false,
  );
  static final RegExp _scopeAttrRe = RegExp(
    r'''scope\s*=\s*["'](global|assistant)["']''',
    caseSensitive: false,
  );
  static final RegExp _valenceAttrRe = RegExp(
    r'''valence\s*=\s*["']([^"']+)["']''',
    caseSensitive: false,
  );
  static final RegExp _arousalAttrRe = RegExp(
    r'''arousal\s*=\s*["']([^"']+)["']''',
    caseSensitive: false,
  );
  static final RegExp _importanceAttrRe = RegExp(
    r'''importance\s*=\s*["']([^"']+)["']''',
    caseSensitive: false,
  );
  static final RegExp _pinnedAttrRe = RegExp(
    r'''pinned\s*=\s*["'](true|false)["']''',
    caseSensitive: false,
  );

  static double? _attrDouble(RegExp re, String attrs) {
    final raw = re.firstMatch(attrs)?.group(1);
    if (raw == null) return null;
    final value = double.tryParse(raw.trim());
    return value?.isFinite == true ? value : null;
  }

  static String resolveTemplate({
    required MemoryPromptLang lang,
    String? overrideZh,
    String? overrideEn,
  }) {
    if (lang == MemoryPromptLang.zh) {
      final o = overrideZh?.trim();
      if (o != null && o.isNotEmpty) return o;
      return MemoryPrompts.extractZh;
    }
    final o = overrideEn?.trim();
    if (o != null && o.isNotEmpty) return o;
    return MemoryPrompts.extractEn;
  }

  static String buildPrompt({
    required MemoryPromptLang lang,
    required String conversation,
    required String existingMemory,
    required MemoryWriteScope writeScope,
    String? overrideZh,
    String? overrideEn,
  }) {
    var template = resolveTemplate(
      lang: lang,
      overrideZh: overrideZh,
      overrideEn: overrideEn,
    );

    final toolDefault =
        writeScope == MemoryWriteScope.toolDefaultGlobal ||
        writeScope == MemoryWriteScope.toolDefaultAssistant;
    if (toolDefault) {
      final rule = MemoryPrompts.extractToolDefaultScopeRuleFor(lang);
      final marker = lang == MemoryPromptLang.zh
          ? '## 已有记忆'
          : '## Existing memory';
      if (template.contains(marker)) {
        template = template.replaceFirst(marker, '$rule\n\n$marker');
      } else {
        template = '$template\n\n$rule';
      }
    }

    return template
        .replaceAll('{{existingMemory}}', existingMemory)
        .replaceAll('{{conversation}}', conversation);
  }

  /// Parse Extract XML. Requires an `<extracted` tag; otherwise [malformed].
  ///
  /// Invalid types / empty content are dropped. Caps at [maxItems].
  static MemoryExtractParseResult parse(String response) {
    if (!_extractedOpenRe.hasMatch(response)) {
      return MemoryExtractParseResult.malformed();
    }

    final items = <MemoryExtractedItem>[];
    for (final match in _itemRe.allMatches(response)) {
      if (items.length >= maxItems) break;
      final attrs = match.group(1) ?? '';
      final body = (match.group(2) ?? '').trim();
      if (body.isEmpty) continue;
      final typeMatch = _typeAttrRe.firstMatch(attrs);
      if (typeMatch == null) continue;
      MemoryType type;
      try {
        type = MemoryEntry.typeFromString(typeMatch.group(1)!.toLowerCase());
      } catch (_) {
        continue;
      }
      final scopeMatch = _scopeAttrRe.firstMatch(attrs);
      final valence = _attrDouble(_valenceAttrRe, attrs);
      final arousal = _attrDouble(_arousalAttrRe, attrs);
      final importance = _attrDouble(_importanceAttrRe, attrs);
      final pinned =
          _pinnedAttrRe.firstMatch(attrs)?.group(1)?.toLowerCase() == 'true';
      items.add(
        MemoryExtractedItem(
          type: type,
          content: body,
          scopeAttr: scopeMatch?.group(1)?.toLowerCase(),
          valence: valence?.clamp(-1.0, 1.0).toDouble(),
          arousal: arousal?.clamp(0.0, 1.0).toDouble(),
          importance: importance?.clamp(0.0, 1.0).toDouble(),
          pinned: pinned,
        ),
      );
    }
    return MemoryExtractParseResult.ok(items);
  }
}
