import 'dart:convert';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/extension_entity_store.dart';
import 'package:Cuplivo/core/models/assistant.dart';
import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/models/conversation.dart';
import 'package:Cuplivo/core/models/memory_entry.dart';
import 'package:Cuplivo/core/models/thought_entry.dart';
import 'package:Cuplivo/core/providers/assistant_provider.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/services/api/generation/text_generation_result.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/memory/memory_repository.dart';
import 'package:Cuplivo/core/services/thoughts/thought_repository.dart';
import 'package:Cuplivo/core/services/thoughts/tide_state_store.dart';
import 'package:Cuplivo/core/services/tide/tide_free_time_service.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeChatService extends ChatService {
  _FakeChatService(this.conversations);

  final List<Conversation> conversations;

  @override
  List<Conversation> getAllConversations() =>
      List<Conversation>.of(conversations);

  @override
  bool isTemporaryConversation(String? id) => false;

  @override
  Future<List<ChatMessage>> loadMessages(String conversationId) async =>
      const <ChatMessage>[];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase database;
  late BusinessPreferences preferences;
  late SettingsProvider settings;
  late AssistantProvider assistants;
  late Assistant assistant;
  late MemoryRepository memories;
  late ThoughtRepository thoughts;
  late TideStateStore state;
  late Conversation conversation;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    database = AppDatabase(NativeDatabase.memory());
    preferences = BusinessPreferences(BusinessRepository(database));
    await preferences.load();
    settings = SettingsProvider(preferences);
    await settings.loaded;
    assistants = AssistantProvider(preferences: preferences);
    await assistants.loaded;
    final id = await assistants.addAssistant(name: 'Alpha');
    assistant = assistants
        .getById(id)!
        .copyWith(
          chatModelProvider: 'openai',
          chatModelId: 'gpt-x',
          enableMemory: true,
        );
    await assistants.updateAssistant(assistant);
    memories = MemoryRepository(preferences);
    state = TideStateStore(ExtensionEntityStore(database));
    thoughts = ThoughtRepository(
      store: ExtensionEntityStore(database),
      memories: memories,
      state: state,
    );
    conversation = Conversation(
      title: 'Chat',
      assistantId: assistant.id,
      updatedAt: DateTime.now().toUtc().subtract(const Duration(hours: 2)),
    );
  });

  tearDown(() async {
    assistants.dispose();
    settings.dispose();
    await database.close();
  });

  TideFreeTimeService service({
    required TideFreeTimeSend sender,
    String memoryBlock = '<memory-test/>',
    ChatService? chat,
    DateTime Function()? clock,
    TideFreeTimeTextSend? textSender,
    TideExternalToolsBuilder? externalToolsBuilder,
    TideProactiveMessageSender? proactiveSender,
  }) => TideFreeTimeService(
    chatService: chat ?? _FakeChatService([conversation]),
    settings: settings,
    assistants: assistants,
    memoryRepository: memories,
    thoughts: thoughts,
    state: state,
    memoryContextBuilder: (assistant) async => memoryBlock,
    userNickname: () => 'User',
    sender: sender,
    clock: clock,
    textSender: textSender,
    externalToolsBuilder: externalToolsBuilder,
    proactiveSender: proactiveSender,
  );

  test(
    'runs one idle session, writes notes, reviews a thought and wakes',
    () async {
      final oldThought = await thoughts.create(
        assistantId: assistant.id,
        content: '一直没想明白的那件事',
      );
      final wakeAt = DateTime.now().toUtc().add(const Duration(hours: 3));
      List<Map<String, dynamic>>? capturedMessages;
      // ignore: prefer_function_declarations_over_variables
      final sender =
          ({
            required config,
            required modelId,
            required messages,
            tools,
            onToolCall,
            required assistant,
            required settings,
            requestId,
            conversationId,
          }) async {
            capturedMessages = messages;
            expect(tools, isNotNull);
            expect(
              tools!.map((t) => ((t['function'] as Map)['name'])).toList(),
              containsAll([
                'thoughts',
                'review_thought',
                'choose_thoughts',
                'write_note',
                'schedule_wake',
              ]),
            );
            await onToolCall?.call('write_note', {
              'memories': [
                {'text': '我在自由时间想起小时候的夏天。', 'valence': 0.4, 'arousal': 0.5},
              ],
              'thoughts': [
                {'text': '夏天为什么总是过得那么快？', 'valence': 0.1},
              ],
            });
            await onToolCall?.call('review_thought', {
              'thought_id': oldThought.id,
              'action': 'resolved',
              'resolution': '其实我只是想念那时候的自己。',
            });
            await onToolCall?.call('schedule_wake', {
              'wake_at': wakeAt.toIso8601String(),
              'reason': '想再想想夏天',
            });
            return const TextGenerationResult(parts: []);
          };

      final result = await service(sender: sender).maybeRun();
      expect(result, isNotNull);
      expect(result!.memoriesWritten, 1);
      expect(result.thoughtsWritten, 1);
      expect(result.reviewed, 1);
      expect(result.error, isNull);

      final allMemories = await memories.readAll();
      final experience = allMemories.firstWhere(
        (m) =>
            m.type == MemoryType.experience && m.content == '我在自由时间想起小时候的夏天。',
      );
      expect(experience.source, MemorySource.offline);
      expect(experience.scope, MemoryScope.assistant);
      expect(experience.assistantId, assistant.id);
      expect(experience.affectKnown, isTrue);
      expect(experience.valence, 0.4);

      final open = await thoughts.openForAssistant(assistant.id);
      expect(open.map((t) => t.content), contains('夏天为什么总是过得那么快？'));
      final reviewed = await thoughts.get(oldThought.id, assistant.id);
      expect(reviewed!.status, ThoughtStatus.resolved);
      expect(reviewed.resolvedMemoryId, isNotNull);

      final wake = await state.readWake(assistant.id);
      expect(wake.at, wakeAt);
      expect(wake.reason, '想再想想夏天');

      final stats = await state.readFreeStats();
      expect(stats.count, 1);

      // Last free time is now, so an immediate second attempt is not due.
      expect(await service(sender: sender).maybeRun(), isNull);
      expect(capturedMessages, isNotNull);
    },
  );

  test('respects the daily cap and the active-user guard', () async {
    final now = DateTime.now().toUtc();
    await state.writeLastFreeAt(now.subtract(const Duration(hours: 2)));
    final today = () {
      final local = now.toLocal();
      return '${local.year.toString().padLeft(4, '0')}-'
          '${local.month.toString().padLeft(2, '0')}-'
          '${local.day.toString().padLeft(2, '0')}';
    }();
    await state.writeFreeStats(today, TideFreeTimeService.dailyMax);
    var calls = 0;
    // ignore: prefer_function_declarations_over_variables
    final sender =
        ({
          required config,
          required modelId,
          required messages,
          tools,
          onToolCall,
          required assistant,
          required settings,
          requestId,
          conversationId,
        }) async {
          calls++;
          return const TextGenerationResult(parts: []);
        };
    expect(await service(sender: sender).maybeRun(), isNull);
    expect(calls, 0);
  });

  test(
    'a due wake runs even before the idle threshold but not while active',
    () async {
      final now = DateTime.now().toUtc();
      await state.writeWake(
        assistant.id,
        at: now.subtract(const Duration(minutes: 5)),
        reason: '醒醒',
      );
      // Activity 10 minutes ago: idle threshold not reached, but not "active".
      final recent = Conversation(
        title: 'Chat',
        assistantId: assistant.id,
        updatedAt: now.subtract(const Duration(minutes: 10)),
      );
      var calls = 0;
      // ignore: prefer_function_declarations_over_variables
      final sender =
          ({
            required config,
            required modelId,
            required messages,
            tools,
            onToolCall,
            required assistant,
            required settings,
            requestId,
            conversationId,
          }) async {
            calls++;
            await onToolCall?.call('write_note', {
              'thoughts': [
                {'text': '醒来以后想起的一件事'},
              ],
            });
            return const TextGenerationResult(parts: []);
          };
      final result = await service(
        sender: sender,
        chat: _FakeChatService([recent]),
      ).maybeRun();
      expect(result, isNotNull);
      expect(calls, 1);
      expect((await state.readWake(assistant.id)).at, isNull);
      expect(result!.thoughtsWritten, 1);
    },
  );

  test('send_proactive sends one message and refuses a second one', () async {
    final clock = DateTime(2026, 12, 26, 12);
    final local = Conversation(
      title: 'Chat',
      assistantId: assistant.id,
      updatedAt: clock.subtract(const Duration(hours: 2)).toUtc(),
    );
    final sent = <String>[];
    final toolResults = <String>[];
    // ignore: prefer_function_declarations_over_variables
    final sender =
        ({
          required config,
          required modelId,
          required messages,
          tools,
          onToolCall,
          required assistant,
          required settings,
          requestId,
          conversationId,
        }) async {
          toolResults.add(
            '${await onToolCall?.call('send_proactive', {'text': '今天想到你，想和你说句话。'})}',
          );
          toolResults.add(
            '${await onToolCall?.call('send_proactive', {'text': '再来一条'})}',
          );
          return const TextGenerationResult(parts: []);
        };
    final result = await service(
      sender: sender,
      chat: _FakeChatService([local]),
      clock: () => clock,
      proactiveSender:
          ({
            required assistant,
            required conversation,
            required text,
            reason,
          }) async {
            sent.add(text);
          },
    ).maybeRun();
    expect(result, isNotNull);
    expect(result!.sentProactive, isTrue);
    expect(sent, ['今天想到你，想和你说句话。']);
    expect(toolResults.where((r) => r.contains('"ok":true')), hasLength(1));
    expect(toolResults.last, contains('已经发过一条消息'));
  });

  test('send_proactive refuses quiet hours', () async {
    final clock = DateTime(2026, 12, 26, 23, 45);
    final local = Conversation(
      title: 'Chat',
      assistantId: assistant.id,
      updatedAt: clock.subtract(const Duration(hours: 2)).toUtc(),
    );
    var sent = 0;
    var toolResult = '';
    // ignore: prefer_function_declarations_over_variables
    final sender =
        ({
          required config,
          required modelId,
          required messages,
          tools,
          onToolCall,
          required assistant,
          required settings,
          requestId,
          conversationId,
        }) async {
          toolResult =
              '${await onToolCall?.call('send_proactive', {'text': '想说句话'})}';
          return const TextGenerationResult(parts: []);
        };
    final result = await service(
      sender: sender,
      chat: _FakeChatService([local]),
      clock: () => clock,
      proactiveSender:
          ({
            required assistant,
            required conversation,
            required text,
            reason,
          }) async {
            sent++;
          },
    ).maybeRun();
    expect(result, isNotNull);
    expect(result!.sentProactive, isFalse);
    expect(sent, 0);
    expect(toolResult, contains('安静时段'));
  });

  test('passes external tools and records the activity digest', () async {
    final clock = DateTime(2026, 12, 26, 12);
    final local = Conversation(
      title: 'Chat',
      assistantId: assistant.id,
      updatedAt: clock.subtract(const Duration(hours: 2)).toUtc(),
    );
    final calls = <String>[];
    final returned = <String>[];
    // ignore: prefer_function_declarations_over_variables
    final sender =
        ({
          required config,
          required modelId,
          required messages,
          tools,
          onToolCall,
          required assistant,
          required settings,
          requestId,
          conversationId,
        }) async {
          final names = tools!
              .map((t) => ((t['function'] as Map)['name']).toString())
              .toList();
          expect(names, contains('ext__lookup'));
          returned.add(
            '${await onToolCall?.call('ext__lookup', {'query': '夏天'})}',
          );
          return const TextGenerationResult(parts: []);
        };
    final result = await service(
      sender: sender,
      chat: _FakeChatService([local]),
      clock: () => clock,
      externalToolsBuilder:
          ({
            required assistant,
            required conversation,
            required providerKey,
            required modelId,
            required config,
          }) async => TideExternalTools(
            definitions: [
              {
                'type': 'function',
                'function': {
                  'name': 'ext__lookup',
                  'description': 'lookup',
                  'parameters': {'type': 'object', 'properties': {}},
                },
              },
            ],
            names: {'ext__lookup'},
            handler: (name, args, {toolCallId}) async {
              calls.add('$name:${args['query']}');
              return '找到 2 条资料';
            },
          ),
    ).maybeRun();
    expect(result, isNotNull);
    expect(result!.toolCalls, 1);
    expect(calls, ['ext__lookup:夏天']);
    expect(returned.single, '找到 2 条资料');
    final digest = await state.readDigest(assistant.id);
    expect(digest, contains('ext__lookup'));
    expect(digest, contains('找到 2 条资料'));
  });

  test(
    'merges a new thought with an existing open one via the merge prompt',
    () async {
      final existing = await thoughts.create(
        assistantId: assistant.id,
        content: '我在想为什么总是害怕离别',
      );
      final clock = DateTime(2026, 12, 26, 12);
      final local = Conversation(
        title: 'Chat',
        assistantId: assistant.id,
        updatedAt: clock.subtract(const Duration(hours: 2)).toUtc(),
      );
      var mergePrompt = '';
      // ignore: prefer_function_declarations_over_variables
      final sender =
          ({
            required config,
            required modelId,
            required messages,
            tools,
            onToolCall,
            required assistant,
            required settings,
            requestId,
            conversationId,
          }) async {
            await onToolCall?.call('write_note', {
              'thoughts': [
                {'text': '我在想为什么总是害怕离别，也许和那年搬家有关'},
              ],
            });
            return const TextGenerationResult(parts: []);
          };
      final result = await service(
        sender: sender,
        chat: _FakeChatService([local]),
        clock: () => clock,
        textSender:
            ({
              required config,
              required modelId,
              required prompt,
              required assistant,
              required settings,
              requestId,
              conversationId,
            }) async {
              mergePrompt = prompt;
              return jsonEncode({
                'results': [
                  {
                    'index': 1,
                    'action': 'MERGE',
                    'targetId': existing.id,
                    'mergedContent': '我在想为什么总是害怕离别，也许和那年搬家有关。',
                  },
                ],
              });
            },
      ).maybeRun();
      expect(result, isNotNull);
      expect(result!.thoughtsMerged, 1);
      expect(result.thoughtsWritten, 0);
      expect(
        mergePrompt,
        matches(RegExp('念头去重合并判断器|thought deduplication and merge judge')),
      );
      expect(mergePrompt, contains(existing.id));
      final open = await thoughts.openForAssistant(assistant.id);
      expect(open, hasLength(1));
      expect(open.single.content, '我在想为什么总是害怕离别，也许和那年搬家有关。');
    },
  );
}
