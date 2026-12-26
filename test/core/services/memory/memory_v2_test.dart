import 'dart:convert';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_data.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/database/extension_entity_store.dart';
import 'package:Cuplivo/core/models/memory_entry.dart';
import 'package:Cuplivo/core/services/memory/memory_repository.dart';
import 'package:Cuplivo/core/services/thoughts/thought_repository.dart';
import 'package:Cuplivo/core/services/thoughts/tide_state_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late AppDatabase database;
  late BusinessPreferences preferences;
  late MemoryRepository memories;
  late ChatDatabaseRepository chatRepository;
  late ThoughtRepository thoughts;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    preferences = BusinessPreferences(BusinessRepository(database));
    await preferences.load();
    final raw = preferences.getString(BusinessEntityKind.assistant.sourceKey);
    final list = <Map<String, dynamic>>[
      if (raw != null && raw.isNotEmpty)
        for (final item in jsonDecode(raw) as List)
          (item as Map).cast<String, dynamic>(),
      {'id': 'a1', 'name': 'Alpha'},
    ];
    await preferences.setString(
      BusinessEntityKind.assistant.sourceKey,
      jsonEncode(list),
    );
    memories = MemoryRepository(preferences);
    chatRepository = ChatDatabaseRepository(database);
    await chatRepository.ensureReady();
    thoughts = ThoughtRepository(
      store: ExtensionEntityStore(database),
      memories: memories,
      state: TideStateStore(ExtensionEntityStore(database)),
    );
  });

  tearDown(() => database.close());

  test('experience must be assistant-scoped and is not a user type', () async {
    final experience = await memories.create(
      scope: MemoryScope.assistant,
      assistantId: 'a1',
      type: MemoryType.experience,
      content: '我今天在自由时间里想起小时候的夏天。',
      source: MemorySource.offline,
    );
    expect(experience.type, MemoryType.experience);
    expect(experience.scope, MemoryScope.assistant);
    await expectLater(
      memories.create(
        scope: MemoryScope.global,
        type: MemoryType.experience,
        content: '不应允许的全局经历',
        source: MemorySource.manual,
      ),
      throwsArgumentError,
    );
  });

  test('snapshot data splits user memory, self memory and thoughts', () async {
    await memories.create(
      scope: MemoryScope.global,
      type: MemoryType.identity,
      content: '用户喜欢简洁的回答。',
      source: MemorySource.manual,
    );
    await memories.create(
      scope: MemoryScope.assistant,
      assistantId: 'a1',
      type: MemoryType.experience,
      content: '我在雨里走了一圈。',
      source: MemorySource.offline,
    );
    await thoughts.create(assistantId: 'a1', content: '雨声为什么让人安静？');
    final data = await chatRepository.readMemorySnapshotData(
      assistantId: 'a1',
      includeUserProfile: true,
    );
    expect(data.memories.map((e) => e.type), [MemoryType.identity]);
    expect(data.selfMemories, hasLength(1));
    expect(data.selfMemories.single.content, '我在雨里走了一圈。');
    expect(data.thoughts, hasLength(1));
    expect(data.thoughts.single.content, '雨声为什么让人安静？');
  });

  test(
    'settle cools and archives, exempts identity/pinned, reinforce revives',
    () async {
      final workflow = await memories.create(
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        content: '用户调试时习惯先看日志。',
        source: MemorySource.manual,
      );
      final identity = await memories.create(
        scope: MemoryScope.global,
        type: MemoryType.identity,
        content: '用户住在杭州。',
        source: MemorySource.manual,
      );
      final pinned = await memories.create(
        scope: MemoryScope.global,
        type: MemoryType.workflow,
        content: '用户永远先备份再升级。',
        source: MemorySource.manual,
        pinned: true,
      );
      final later = DateTime.now().toUtc().add(const Duration(days: 25));
      final counts = await memories.settle(now: later);
      expect(counts['updated'], greaterThan(0));
      final all = await memories.readAll();
      final w = all.firstWhere((e) => e.id == workflow.id);
      final i = all.firstWhere((e) => e.id == identity.id);
      final p = all.firstWhere((e) => e.id == pinned.id);
      expect(w.status, MemoryStatus.cold);
      expect(w.strength, lessThan(0.5));
      expect(i.status, MemoryStatus.active);
      expect(p.status, MemoryStatus.active);

      final revived = await memories.reinforce(w.id, delta: 0.1);
      expect(revived!.status, MemoryStatus.active);
      expect(revived.strength, greaterThan(w.strength));

      final muchLater = later.add(const Duration(days: 120));
      await memories.settle(now: muchLater);
      final archived = (await memories.readAll()).firstWhere(
        (e) => e.id == workflow.id,
      );
      expect(archived.status, MemoryStatus.archived);
      expect(archived.archiveReason, contains('forgetting'));
    },
  );

  test('restore resets strength and archive reason', () async {
    final entry = await memories.create(
      scope: MemoryScope.global,
      type: MemoryType.voice,
      content: '用户说话喜欢用短句。',
      source: MemorySource.manual,
    );
    await memories.archive(entry.id, reason: 'manual');
    final archived = (await memories.readAll()).firstWhere(
      (e) => e.id == entry.id,
    );
    expect(archived.status, MemoryStatus.archived);
    expect(archived.archiveReason, 'manual');
    await memories.restore(entry.id);
    final restored = (await memories.readAll()).firstWhere(
      (e) => e.id == entry.id,
    );
    expect(restored.status, MemoryStatus.active);
    expect(restored.strength, 1.0);
    expect(restored.archiveReason, isNull);
  });
}
