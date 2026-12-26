import '../memory/memory_prompts.dart';

/// Model-facing prompts for the thought system. Kept separate from the user
/// memory prompts so the two pipelines cannot overwrite each other.
abstract final class ThoughtPrompts {
  ThoughtPrompts._();

  static const String mergeZh = '''
你是念头去重合并判断器。判断每条新念头与已有 open 念头的关系。

## 新念头
{{items}}

## 已有 open 念头
{{entries}}

对每条新念头给出一个判断：
- NEW：没有表达同一件事的已有念头，应新增
- MERGE：与某条已有念头表达的是同一件事，应合并；mergedContent 输出合并后的完整内容，保留双方重要信息，不要丢掉原意，也不要写成流水账
- SKIP：已有念头已经包含这个意思，无需新增

targetId 只能用上面列出的已有念头 id；NEW 和 SKIP 可以留空。
只输出 JSON，不要解释：
{"results":[{"index":1,"action":"NEW","targetId":null,"mergedContent":null}]}
''';

  static const String mergeEn = '''
You are a thought deduplication and merge judge. Decide how each new thought relates to the existing open thoughts.

## New thoughts
{{items}}

## Existing open thoughts
{{entries}}

For each new thought give one decision:
- NEW: no existing thought expresses the same thing; create it
- MERGE: an existing thought expresses the same thing; mergedContent is the complete merged thought, keeping the important meaning of both sides and not turning it into a log
- SKIP: an existing thought already covers this; do not create another

targetId must be one of the existing thought ids listed above; NEW and SKIP may leave it empty.
Output JSON only, no explanation:
{"results":[{"index":1,"action":"NEW","targetId":null,"mergedContent":null}]}
''';

  static String mergeTemplate(MemoryPromptLang lang) =>
      lang == MemoryPromptLang.zh ? mergeZh : mergeEn;

  static String buildMergePrompt({
    required MemoryPromptLang lang,
    required String items,
    required String entries,
  }) => mergeTemplate(
    lang,
  ).replaceAll('{{items}}', items).replaceAll('{{entries}}', entries);
}
