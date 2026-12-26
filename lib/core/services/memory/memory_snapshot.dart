import '../../database/chat_database_repository.dart';
import '../../models/assistant.dart';
import '../../models/memory_entry.dart';
import '../../models/thought_entry.dart';
import 'memory_block_builder.dart';
import 'memory_prompts.dart';

typedef MemorySnapshotState = ({String prefix, String hash, bool isEmpty});

/// The same effective profile and memory blocks for requests and usage caches.
Future<MemorySnapshotState> readMemorySnapshot({
  required ChatDatabaseRepository repository,
  required Assistant assistant,
  required MemoryPromptLang lang,
  required int maxItems,
}) async {
  final data = await repository.readMemorySnapshotData(
    assistantId: assistant.id,
    includeUserProfile: assistant.canUseUserProfile,
  );
  final fields = data.profile;
  final visible = data.memories;
  final selfMemories = assistant.enableMemory
      ? data.selfMemories
      : const <MemoryEntry>[];
  final thoughts = assistant.enableMemory
      ? data.thoughts
      : const <ThoughtEntry>[];
  final totals = <MemoryType, int>{};
  for (final entry in visible) {
    totals.update(entry.type, (count) => count + 1, ifAbsent: () => 1);
  }
  final profileBlock = assistant.canUseUserProfile
      ? MemoryBlockBuilder.buildProfileBlock(fields: fields, lang: lang)
      : '';
  final memoryBlock = MemoryBlockBuilder.buildMemoryBlock(
    visible: visible,
    totalByType: totals,
    lang: lang,
    maxItems: maxItems,
    fullInjectionTypes: assistant.memoryFullInjectionTypes,
    selfMemories: selfMemories,
    thoughts: thoughts,
  );
  return (
    prefix: MemoryBlockBuilder.buildFullSnapshotPrefix(
      profileBlock,
      memoryBlock,
      lang,
    ),
    hash: MemoryBlockBuilder.hashBlocks(profileBlock, memoryBlock),
    isEmpty:
        visible.isEmpty &&
        selfMemories.isEmpty &&
        thoughts.isEmpty &&
        fields.every((field) => field.value.trim().isEmpty),
  );
}
