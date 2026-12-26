import 'dart:convert';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_data.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/extension_entity_store.dart';
import 'package:Cuplivo/core/models/memory_entry.dart';
import 'package:Cuplivo/core/models/thought_entry.dart';
import 'package:Cuplivo/core/services/memory/memory_repository.dart';
import 'package:Cuplivo/core/services/thoughts/thought_repository.dart';
import 'package:Cuplivo/core/services/thoughts/tide_state_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late AppDatabase database;
  late BusinessPreferences preferences;
  late MemoryRepository memories;
  late ThoughtRepository thoughts;
  late TideStateStore state;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    preferences = BusinessPreferences(BusinessRepository(database));
    await preferences.load();
    final raw = preferences.getString(BusinessEntityKind.assistant.sourceKey);
    final list = <Map<String, dynamic>>[
      if (raw != null && raw.isNotEmpty)
        for (final item in jsonDecode(raw) as List)
          (item as Map).cast<String, dynamic>(),
    ];
    list
      ..add({'id': 'a1', 'name': 'Alpha'})
      ..add({'id': 'a2', 'name': 'Beta'});
    await preferences.setString(
      BusinessEntityKind.assistant.sourceKey,
      jsonEncode(list),
    );
    memories = MemoryRepository(preferences);
    state = TideStateStore(ExtensionEntityStore(database));
    thoughts = ThoughtRepository(
      store: ExtensionEntityStore(database),
      memories: memories,
      state: state,
    );
  });

  tearDown(() => database.close());

  test(
    'creates open thoughts per assistant and dedupes similar ones',
    () async {
      final first = await thoughts.create(
        assistantId: 'a1',
        content: '今天想起海边的那场雨，伞被风吹翻了。',
        source: 'offline',
        valence: -0.2,
        arousal: 0.4,
        affectKnown: true,
      );
      final again = await thoughts.create(
        assistantId: 'a1',
        content: '今天想起海边的那场雨，伞被风吹翻了',
      );
      expect(again.id, first.id);
      expect(await thoughts.openForAssistant('a1'), hasLength(1));
      expect(await thoughts.openForAssistant('a2'), isEmpty);
    },
  );

  test('review resolved writes an assistant experience memory', () async {
    final thought = await thoughts.create(
      assistantId: 'a1',
      content: '一直回避的那句话到底是什么？',
      valence: -0.4,
      arousal: 0.6,
      affectKnown: true,
    );
    final resolved = await thoughts.review(
      id: thought.id,
      assistantId: 'a1',
      target: ThoughtStatus.resolved,
      resolution: '其实只是怕被拒绝，说出来就好了。',
    );
    expect(resolved.status, ThoughtStatus.resolved);
    expect(resolved.resolvedMemoryId, isNotNull);

    final all = await memories.readAll();
    final memory = all.firstWhere((m) => m.id == resolved.resolvedMemoryId);
    expect(memory.type, MemoryType.experience);
    expect(memory.scope, MemoryScope.assistant);
    expect(memory.assistantId, 'a1');
    expect(memory.source, MemorySource.thought);
    expect(memory.content, '其实只是怕被拒绝，说出来就好了。');
    expect(memory.affectKnown, isTrue);
    expect(memory.valence, closeTo(-0.4, 1e-9));
  });

  test('review shelved grows 14 → 30 days; dropped archives', () async {
    final now = DateTime.utc(2026, 12, 1, 10);
    final thought = await thoughts.create(
      assistantId: 'a1',
      content: '要不要把这件事告诉别人',
      now: now,
    );
    final first = await thoughts.review(
      id: thought.id,
      assistantId: 'a1',
      target: ThoughtStatus.shelved,
      now: now,
    );
    expect(first.status, ThoughtStatus.shelved);
    expect(first.shelvedUntil, now.add(const Duration(days: 14)));
    expect(first.shelveCount, 1);

    await thoughts.restore(id: thought.id, assistantId: 'a1', now: now);
    final second = await thoughts.review(
      id: thought.id,
      assistantId: 'a1',
      target: ThoughtStatus.shelved,
      now: now,
    );
    expect(second.shelvedUntil, now.add(const Duration(days: 30)));
    expect(second.shelveCount, 2);

    await thoughts.restore(id: thought.id, assistantId: 'a1', now: now);
    final dropped = await thoughts.review(
      id: thought.id,
      assistantId: 'a1',
      target: ThoughtStatus.dropped,
      reason: '不想了',
      now: now,
    );
    expect(dropped.status, ThoughtStatus.dropped);
    expect(dropped.archiveReason, '不想了');
    expect(dropped.archivedAt, isNotNull);
  });

  test('pocket is per assistant, capped and cleared by review', () async {
    final a = await thoughts.create(
      assistantId: 'a1',
      content: 'alpha thought',
    );
    final b = await thoughts.create(assistantId: 'a1', content: 'beta thought');
    final c = await thoughts.create(
      assistantId: 'a1',
      content: 'gamma thought',
    );
    final chosen = await thoughts.setPocket(
      assistantId: 'a1',
      thoughtIds: [a.id, b.id],
    );
    expect(chosen.map((t) => t.id), [a.id, b.id]);
    expect(await thoughts.pocketFor('a1'), hasLength(2));
    expect(await thoughts.pocketFor('a2'), isEmpty);

    await thoughts.review(
      id: a.id,
      assistantId: 'a1',
      target: ThoughtStatus.dropped,
      reason: 'test',
    );
    expect((await thoughts.pocketFor('a1')).map((t) => t.id), [b.id]);

    await expectLater(
      thoughts.setPocket(
        assistantId: 'a1',
        thoughtIds: [a.id, b.id, c.id, 'x'],
      ),
      throwsA(isA<ThoughtValidationException>()),
    );
  });

  test('archiveLowArousal archives old calm thoughts only', () async {
    final now = DateTime.utc(2026, 12, 1, 10);
    final calm = await thoughts.create(
      assistantId: 'a1',
      content: '很轻很淡的念头',
      arousal: 0.1,
      affectKnown: true,
      now: now.subtract(const Duration(days: 15)),
    );
    final strong = await thoughts.create(
      assistantId: 'a1',
      content: '很强烈的念头',
      arousal: 0.8,
      affectKnown: true,
      now: now.subtract(const Duration(days: 15)),
    );
    final young = await thoughts.create(
      assistantId: 'a1',
      content: '刚出现的念头',
      arousal: 0.1,
      affectKnown: true,
      now: now.subtract(const Duration(days: 2)),
    );
    final count = await thoughts.archiveLowArousal(now: now);
    expect(count, 1);
    expect((await thoughts.get(calm.id, 'a1'))!.status, ThoughtStatus.dropped);
    expect((await thoughts.get(calm.id, 'a1'))!.archiveReason, 'low_arousal');
    expect((await thoughts.get(strong.id, 'a1'))!.status, ThoughtStatus.open);
    expect((await thoughts.get(young.id, 'a1'))!.status, ThoughtStatus.open);
  });

  test('open review limit is enforced', () async {
    for (var i = 0; i < 30; i++) {
      await thoughts.create(
        assistantId: 'a1',
        content: 'alpha${i}beta${i * 7919}gamma',
      );
    }
    await expectLater(
      thoughts.create(assistantId: 'a1', content: 'omega9918117733delta'),
      throwsA(isA<ThoughtLimitException>()),
    );
  });

  test('ensurePocket auto-picks three open thoughts by default', () async {
    for (final content in ['海边那场雨把伞吹翻了', '深夜路灯下的猫', '桌上的书还没合上', '窗外的风有点凉']) {
      await thoughts.create(assistantId: 'a1', content: content);
    }
    final pocket = await thoughts.ensurePocket('a1');
    expect(pocket, hasLength(3));
    expect(await thoughts.pocketFor('a1'), hasLength(3));
  });
}
