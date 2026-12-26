import 'package:Cuplivo/core/models/memory_entry.dart';
import 'package:Cuplivo/core/models/thought_entry.dart';
import 'package:Cuplivo/core/services/memory/memory_block_builder.dart';
import 'package:Cuplivo/core/services/memory/memory_prompts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('self memory and thoughts are injected and stay inside the prefix', () {
    final created = DateTime.utc(2026, 12, 1, 10);
    final self = MemoryEntry(
      id: 'mem_self0001',
      scope: MemoryScope.assistant,
      assistantId: 'a1',
      type: MemoryType.experience,
      content: '我在自由时间里想起了小时候的夏天。',
      source: MemorySource.offline,
      createdAt: created,
      updatedAt: created,
    );
    final thought = ThoughtEntry(
      id: 'th_abcdef123456',
      assistantId: 'a1',
      content: '为什么雨声让人安静？',
      status: ThoughtStatus.open,
      createdAt: created,
      updatedAt: created,
    );
    final profile = MemoryBlockBuilder.buildProfileBlock(
      fields: const [],
      lang: MemoryPromptLang.en,
    );
    final memoryBlock = MemoryBlockBuilder.buildMemoryBlock(
      visible: const <MemoryEntry>[],
      totalByType: const {},
      lang: MemoryPromptLang.en,
      maxItems: 10,
      selfMemories: [self],
      thoughts: [thought],
    );
    expect(memoryBlock, contains('<self_memory>'));
    expect(memoryBlock, contains('我在自由时间里想起了小时候的夏天。'));
    expect(memoryBlock, contains('<self_thoughts>'));
    expect(memoryBlock, contains('th_abcdef123456'));

    final prefix = MemoryBlockBuilder.buildFullSnapshotPrefix(
      profile,
      memoryBlock,
      MemoryPromptLang.en,
    );
    final split = MemoryBlockBuilder.splitInjectedPrefix('$prefix用户本轮输入');
    expect(split, isNotNull);
    expect(split!.prefix, prefix);
    expect(split.rest, '用户本轮输入');
  });

  test('experience never leaks into a user_memory block', () {
    final created = DateTime.utc(2026, 12, 1, 10);
    final self = MemoryEntry(
      id: 'mem_self0002',
      scope: MemoryScope.assistant,
      assistantId: 'a1',
      type: MemoryType.experience,
      content: '这是助手自己的经历。',
      source: MemorySource.offline,
      createdAt: created,
      updatedAt: created,
    );
    final block = MemoryBlockBuilder.buildMemoryBlock(
      visible: [self],
      totalByType: const {MemoryType.experience: 1},
      lang: MemoryPromptLang.en,
      maxItems: 10,
    );
    expect(block, isNot(contains('type="experience"')));
    expect(block, isNot(contains('这是助手自己的经历。')));
  });
}
