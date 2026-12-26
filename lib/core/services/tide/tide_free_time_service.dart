import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';

import '../../models/assistant.dart';
import '../../models/conversation.dart';
import '../../models/memory_entry.dart';
import '../../models/thought_entry.dart';
import '../../providers/assistant_provider.dart';
import '../../providers/settings_provider.dart';
import '../../../features/home/utils/model_display_helper.dart';
import '../../../utils/utf16_safe_cut.dart';
import '../api/chat_api_service.dart';
import '../api/reasoning/reasoning_selection.dart';
import '../chat/chat_service.dart';
import '../chat/prompt_transformer.dart';
import '../memory/memory_repository.dart';
import '../proactive_care_message_flow.dart';
import '../thoughts/thought_repository.dart';
import '../thoughts/tide_state_store.dart';

typedef TideFreeTimeSend =
    Future<TextGenerationResult> Function({
      required ProviderConfig config,
      required String modelId,
      required List<Map<String, dynamic>> messages,
      List<Map<String, dynamic>>? tools,
      ToolCallHandler? onToolCall,
      required Assistant assistant,
      required SettingsProvider settings,
      String? requestId,
      String? conversationId,
    });

class TideFreeTimeResult {
  const TideFreeTimeResult({
    required this.assistantId,
    required this.conversationId,
    required this.toolCalls,
    required this.memoriesWritten,
    required this.thoughtsWritten,
    required this.reviewed,
    required this.wokeAt,
    this.error,
  });

  final String assistantId;
  final String conversationId;
  final int toolCalls;
  final int memoriesWritten;
  final int thoughtsWritten;
  final int reviewed;
  final DateTime? wokeAt;
  final String? error;

  bool get wroteAnything =>
      memoriesWritten > 0 || thoughtsWritten > 0 || reviewed > 0;
}

class _TideFreeStop implements Exception {
  const _TideFreeStop(this.reason);
  final String reason;
}

/// App-local free time: one bounded, silent tool loop per idle period or due
/// self-wake. It never sends a user-visible message; it can review thoughts,
/// write self memories and new thoughts, choose the next pocket and schedule
/// its own next wake. This is the mobile-friendly replacement for Tide's
/// backend FREE state machine (no A/W/C triggers, no 30-minute worker).
class TideFreeTimeService {
  TideFreeTimeService({
    required this.chatService,
    required this.settings,
    required this.assistants,
    required this.memoryRepository,
    required this.thoughts,
    required this.state,
    required this.memoryContextBuilder,
    required this.userNickname,
    TideFreeTimeSend? sender,
    DateTime Function()? clock,
  }) : _sender = sender ?? _defaultSend,
       _clock = clock ?? DateTime.now;

  static const Duration idleAfter = Duration(minutes: 30);
  static const int dailyMax = 3;
  static const int maxToolCalls = 12;
  static const Duration maxWallClock = Duration(minutes: 10);
  static const int maxNoteMemories = 10;
  static const int maxNoteThoughts = 2;

  final ChatService chatService;
  final SettingsProvider settings;
  final AssistantProvider assistants;
  final MemoryRepository memoryRepository;
  final ThoughtRepository thoughts;
  final TideStateStore state;
  final Future<String> Function(Assistant assistant) memoryContextBuilder;
  final String Function() userNickname;
  final TideFreeTimeSend _sender;
  final DateTime Function() _clock;

  bool _running = false;

  static Future<TextGenerationResult> _defaultSend({
    required ProviderConfig config,
    required String modelId,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    ToolCallHandler? onToolCall,
    required Assistant assistant,
    required SettingsProvider settings,
    String? requestId,
    String? conversationId,
  }) {
    return ChatApiService.generateMessage(
      config: config,
      modelId: modelId,
      messages: messages,
      tools: tools,
      onToolCall: onToolCall,
      reasoning: selectReasoningRequest(
        settings: settings,
        config: config,
        modelId: modelId,
        assistant: assistant,
      ),
      topP: assistant.topP,
      maxTokens: assistant.maxTokens,
      builtInToolMode: BuiltInToolMode.none,
      skipImageParsing: true,
      requestId: requestId,
      conversationId: conversationId,
    );
  }

  /// Attempts at most one free session. Returns null when it is not time yet,
  /// the daily cap is reached, no eligible conversation exists, or another
  /// session is already running.
  ///
  /// Eligibility reuses care's owner rule: a non-group, non-temporary
  /// conversation whose fixed assistant still exists. Only one session runs
  /// per idle period; after it finishes, the idle clock restarts from now.
  Future<TideFreeTimeResult?> maybeRun() async {
    if (_running) return null;
    _running = true;
    try {
      if (!await state.readFreeEnabled()) return null;
      final now = _clock().toUtc();
      final all = chatService.getAllConversations();
      if (all.isEmpty) return null;
      final assistantById = <String, Assistant>{
        for (final a in assistants.chatAssistants) a.id: a,
      };
      bool eligible(Conversation c) =>
          c.assistantId != null &&
          assistantById.containsKey(c.assistantId) &&
          !c.isGroupConversation &&
          !chatService.isTemporaryConversation(c.id);
      final eligibleConversations = all.where(eligible).toList()
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      if (eligibleConversations.isEmpty) return null;

      final today = _localDate(now);
      final stats = await state.readFreeStats();
      final countToday = stats.date == today ? stats.count : 0;
      if (countToday >= dailyMax) return null;

      final lastActivity = all
          .map((c) => c.updatedAt.toUtc())
          .reduce((a, b) => a.isAfter(b) ? a : b);
      final lastFree = await state.readLastFreeAt();

      // Self-wake wins over idle. A short "user is active" guard keeps a
      // due wake from firing in the middle of an active exchange.
      for (final conversation in eligibleConversations) {
        final assistant = assistantById[conversation.assistantId!]!;
        final wake = await state.readWake(assistant.id);
        final wakeAt = wake.at;
        if (wakeAt == null || wakeAt.isAfter(now)) continue;
        if (now.difference(lastActivity) < const Duration(minutes: 2)) {
          return null;
        }
        await state.clearWake(assistant.id);
        return await _runAndCount(
          conversation: conversation,
          assistant: assistant,
          wakeReason: wake.reason,
          today: today,
          countToday: countToday,
        );
      }

      if (now.difference(lastActivity) < idleAfter) return null;
      if (lastFree != null && now.difference(lastFree) < idleAfter) {
        return null;
      }
      final conversation = eligibleConversations.first;
      return await _runAndCount(
        conversation: conversation,
        assistant: assistantById[conversation.assistantId!]!,
        wakeReason: null,
        today: today,
        countToday: countToday,
      );
    } catch (error, stack) {
      debugPrint('[TideFree] maybeRun failed: $error\n$stack');
      return null;
    } finally {
      _running = false;
    }
  }

  Future<TideFreeTimeResult> _runAndCount({
    required Conversation conversation,
    required Assistant assistant,
    required String? wakeReason,
    required String today,
    required int countToday,
  }) async {
    final now = _clock().toUtc();
    TideFreeTimeResult result;
    try {
      result = await _runSession(
        conversation: conversation,
        assistant: assistant,
        wakeReason: wakeReason,
        now: now,
      );
    } finally {
      // Count attempts, including failures, so a broken provider cannot spin
      // the daily counter forever.
      await state.writeFreeStats(today, countToday + 1);
      await state.writeLastFreeAt(now);
    }
    return result;
  }

  Future<TideFreeTimeResult> _runSession({
    required Conversation conversation,
    required Assistant assistant,
    required String? wakeReason,
    required DateTime now,
  }) async {
    final resolved = resolveChatModel(
      settings,
      conversation: conversation,
      assistant: assistant,
    );
    final providerKey = resolved.providerKey;
    final modelId = resolved.modelId;
    if (providerKey == null || modelId == null) {
      return _emptyResult(assistant, conversation, error: 'no_model');
    }
    final config = settings.getProviderConfig(providerKey);

    // Pocket: ensure, inject, then mark as seen before the request; the model
    // may choose the next pocket during the session.
    final pocket = await thoughts.ensurePocket(assistant.id);
    final messages = await _buildMessages(
      conversation: conversation,
      assistant: assistant,
      pocket: pocket,
      wakeReason: wakeReason,
      now: now,
    );
    await thoughts.consumePocket(assistant.id);

    var toolCalls = 0;
    var memoriesWritten = 0;
    var thoughtsWritten = 0;
    var reviewed = 0;
    DateTime? wokeAt;
    final started = _clock();
    final assistantId = assistant.id;

    Future<Object?> onToolCall(
      String name,
      Map<String, dynamic> args, {
      String? toolCallId,
    }) async {
      toolCalls++;
      if (toolCalls > maxToolCalls ||
          _clock().difference(started) > maxWallClock) {
        throw const _TideFreeStop('budget');
      }
      try {
        switch (name) {
          case 'thoughts':
            final limit = ((args['limit'] as num?)?.toInt() ?? 20).clamp(1, 50);
            final open = await thoughts.openForAssistant(
              assistantId,
              limit: limit,
            );
            return jsonEncode({
              'ok': true,
              'thoughts': [
                for (final t in open)
                  {
                    'id': t.id,
                    'content': t.content,
                    'source': t.source,
                    'due': t.nextReviewAt?.toIso8601String(),
                  },
              ],
            });
          case 'review_thought':
            final id = (args['thought_id'] ?? '').toString().trim();
            final action = (args['action'] ?? '').toString().trim();
            final target = switch (action) {
              'resolved' => ThoughtStatus.resolved,
              'shelved' => ThoughtStatus.shelved,
              'dropped' => ThoughtStatus.dropped,
              _ => null,
            };
            if (id.isEmpty || target == null) {
              return jsonEncode({
                'ok': false,
                'error': '需要 thought_id 和 action (resolved/shelved/dropped)',
              });
            }
            final updated = await thoughts.review(
              id: id,
              assistantId: assistantId,
              target: target,
              resolution: args['resolution']?.toString(),
              reason: args['reason']?.toString(),
            );
            reviewed++;
            return jsonEncode({
              'ok': true,
              'id': updated.id,
              'status': ThoughtEntry.statusToString(updated.status),
              if (updated.resolvedMemoryId != null)
                'resolved_memory_id': updated.resolvedMemoryId,
              if (updated.shelvedUntil != null)
                'shelved_until': updated.shelvedUntil!.toIso8601String(),
            });
          case 'choose_thoughts':
            final raw = args['thought_ids'];
            if (raw is! List) {
              return jsonEncode({'ok': false, 'error': 'thought_ids 必须是字符串数组'});
            }
            final ids = [for (final item in raw) item.toString()];
            final chosen = await thoughts.setPocket(
              assistantId: assistantId,
              thoughtIds: ids,
            );
            return jsonEncode({
              'ok': true,
              'pocket': [
                for (final t in chosen) {'id': t.id, 'content': t.content},
              ],
            });
          case 'write_note':
            final outcome = await _applyNote(
              assistantId: assistantId,
              args: args,
              now: _clock().toUtc(),
            );
            memoriesWritten += outcome.memories;
            thoughtsWritten += outcome.thoughts;
            return jsonEncode({
              'ok': outcome.ok,
              'memories': outcome.memories,
              'thoughts': outcome.thoughts,
              if (outcome.error != null) 'error': outcome.error,
            });
          case 'schedule_wake':
            final rawAt = (args['wake_at'] ?? '').toString().trim();
            final reason = (args['reason'] ?? '').toString().trim();
            final parsed = DateTime.tryParse(rawAt);
            if (parsed == null) {
              return jsonEncode({
                'ok': false,
                'error': 'wake_at 需要 ISO 8601 时间',
              });
            }
            final local = parsed.isUtc ? parsed.toLocal() : parsed;
            final current = _clock();
            if (!local.isAfter(current)) {
              return jsonEncode({'ok': false, 'error': 'wake_at 必须是将来的时间'});
            }
            if (local.difference(current) > const Duration(days: 7)) {
              return jsonEncode({'ok': false, 'error': '最多只能预约 7 天内'});
            }
            await state.writeWake(
              assistantId,
              at: local.toUtc(),
              reason: reason.isEmpty ? null : reason,
            );
            wokeAt = local.toUtc();
            return jsonEncode({'ok': true, 'wake_at': local.toIso8601String()});
          default:
            return jsonEncode({'ok': false, 'error': '未知工具：$name'});
        }
      } on _TideFreeStop {
        rethrow;
      } on ThoughtNotFoundException catch (e) {
        return jsonEncode({'ok': false, 'error': e.toString()});
      } on ThoughtLimitException catch (e) {
        return jsonEncode({'ok': false, 'error': e.toString()});
      } on ThoughtValidationException catch (e) {
        return jsonEncode({'ok': false, 'error': e.toString()});
      } catch (e) {
        debugPrint('[TideFree] tool $name failed: $e');
        return jsonEncode({'ok': false, 'error': '工具执行失败：$e'});
      }
    }

    String? error;
    try {
      await _sender(
        config: config,
        modelId: modelId,
        messages: messages,
        tools: _toolDefinitions(),
        onToolCall: onToolCall,
        assistant: assistant,
        settings: settings,
        requestId: 'tide-free-${assistant.id}-${now.microsecondsSinceEpoch}',
        conversationId: conversation.id,
      ).timeout(const Duration(minutes: 5));
    } on _TideFreeStop catch (e) {
      debugPrint('[TideFree] stopped: ${e.reason}');
    } catch (e) {
      error = e.toString();
      debugPrint('[TideFree] session failed: $e');
    }

    return TideFreeTimeResult(
      assistantId: assistant.id,
      conversationId: conversation.id,
      toolCalls: toolCalls,
      memoriesWritten: memoriesWritten,
      thoughtsWritten: thoughtsWritten,
      reviewed: reviewed,
      wokeAt: wokeAt,
      error: error,
    );
  }

  TideFreeTimeResult _emptyResult(
    Assistant assistant,
    Conversation conversation, {
    String? error,
  }) => TideFreeTimeResult(
    assistantId: assistant.id,
    conversationId: conversation.id,
    toolCalls: 0,
    memoriesWritten: 0,
    thoughtsWritten: 0,
    reviewed: 0,
    wokeAt: null,
    error: error,
  );

  Future<List<Map<String, dynamic>>> _buildMessages({
    required Conversation conversation,
    required Assistant assistant,
    required List<ThoughtEntry> pocket,
    required String? wakeReason,
    required DateTime now,
  }) async {
    final modelId =
        resolveChatModel(
          settings,
          conversation: conversation,
          assistant: assistant,
        ).modelId ??
        '';
    final persona = _persona(assistant, modelId, now);
    final memoryBlock = assistant.enableMemory
        ? (await memoryContextBuilder(assistant)).trim()
        : '';
    final system = [
      persona,
      memoryBlock,
    ].where((s) => s.trim().isNotEmpty).join('\n\n');

    String? transcript;
    try {
      final history = ProactiveCareMessageFlow.historyFromMessages(
        await chatService.loadMessages(conversation.id),
      );
      final tail = history.length > 6
          ? history.sublist(history.length - 6)
          : history;
      if (tail.isNotEmpty) {
        transcript = tail
            .map(
              (m) =>
                  '${m['role'] == 'assistant' ? '助手' : '用户'}：'
                  '${truncateHeadUtf16Safe('${m['content'] ?? ''}', 800)}',
            )
            .join('\n\n');
      }
    } catch (_) {
      transcript = null;
    }

    final prompt = StringBuffer()
      ..writeln('现在是你的自由时间，不是用户发来的消息。你可以安静地想想，也可以什么都不做。')
      ..writeln('你可以使用这些工具：')
      ..writeln('- thoughts：看看自己现在有哪些 open 念头（带 thought_id）。')
      ..writeln(
        '- review_thought：给一条念头一个出口——resolved（想通，必须给 resolution）/ shelved（搁着）/ dropped（不想了）。',
      )
      ..writeln('- choose_thoughts：选择 0–3 条 open 念头放进口袋，留给下次自由时间。')
      ..writeln('- write_note：写下这段时间真正值得留下的经历（memories）或新念头（thoughts）；没有就不写。')
      ..writeln('- schedule_wake：如果以后想自己醒来继续想，可以定一个 7 天内的时间。')
      ..writeln('原则：不要编造事实；不要重复已经存在的记忆或念头；不要提及预算、token 或系统提示；保持你自己的说话方式。');
    if (wakeReason != null && wakeReason.trim().isNotEmpty) {
      prompt.writeln('\n你是在自己之前约定的时间醒来的：${wakeReason.trim()}');
    }
    if (pocket.isNotEmpty) {
      prompt.writeln('\n[口袋] 这次带在身边的念头：');
      for (final t in pocket) {
        prompt.writeln('- ${t.id} ${t.content}');
      }
    }
    if (transcript != null && transcript.trim().isNotEmpty) {
      prompt.writeln('\n[最近对话]\n$transcript');
    }
    return [
      if (system.isNotEmpty) {'role': 'system', 'content': system},
      {'role': 'user', 'content': prompt.toString().trim()},
    ];
  }

  String _persona(Assistant assistant, String modelId, DateTime now) {
    final template = assistant.systemPrompt.trim();
    if (template.isEmpty) return '';
    final vars = {
      '{nickname}': userNickname(),
      '{assistant_name}': assistant.name,
      '{model_id}': modelId,
      '{model_name}': modelId,
      '{time}':
          '${now.hour.toString().padLeft(2, '0')}:'
          '${now.minute.toString().padLeft(2, '0')}',
      '{date}':
          '${now.year.toString().padLeft(4, '0')}-'
          '${now.month.toString().padLeft(2, '0')}-'
          '${now.day.toString().padLeft(2, '0')}',
      '{cur_datetime}': now.toIso8601String(),
    };
    return PromptTransformer.replacePlaceholders(template, vars);
  }

  List<Map<String, dynamic>> _toolDefinitions() => [
    {
      'type': 'function',
      'function': {
        'name': 'thoughts',
        'description': '查看自己当前 open 的念头（带 thought_id）。只读。',
        'parameters': {
          'type': 'object',
          'properties': {
            'limit': {'type': 'integer', 'minimum': 1, 'maximum': 50},
          },
          'required': <String>[],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'review_thought',
        'description':
            '给一条 open 念头一个出口：resolved 想通（必须写 resolution）/ shelved 搁着 / dropped 不想了。',
        'parameters': {
          'type': 'object',
          'properties': {
            'thought_id': {'type': 'string'},
            'action': {
              'type': 'string',
              'enum': ['resolved', 'shelved', 'dropped'],
            },
            'resolution': {'type': 'string'},
            'reason': {'type': 'string'},
          },
          'required': ['thought_id', 'action'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'choose_thoughts',
        'description': '选择 0–3 条 open 念头放进口袋，留给下一次自由时间。空数组表示不带。',
        'parameters': {
          'type': 'object',
          'properties': {
            'thought_ids': {
              'type': 'array',
              'items': {'type': 'string'},
            },
          },
          'required': ['thought_ids'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'write_note',
        'description':
            '记录这段自由时间里值得留下的经历/新念头。不是流水账；没有就不写。memories 写成自己的经历，thoughts 写成新念头；V/A 可省略。',
        'parameters': {
          'type': 'object',
          'properties': {
            'memories': {
              'type': 'array',
              'items': {
                'type': 'object',
                'properties': {
                  'text': {'type': 'string'},
                  'valence': {'type': 'number', 'minimum': -1, 'maximum': 1},
                  'arousal': {'type': 'number', 'minimum': 0, 'maximum': 1},
                  'importance': {'type': 'number', 'minimum': 0, 'maximum': 1},
                },
                'required': ['text'],
              },
            },
            'thoughts': {
              'type': 'array',
              'items': {
                'type': 'object',
                'properties': {
                  'text': {'type': 'string'},
                  'valence': {'type': 'number', 'minimum': -1, 'maximum': 1},
                  'arousal': {'type': 'number', 'minimum': 0, 'maximum': 1},
                },
                'required': ['text'],
              },
            },
            'unfinished': {
              'type': 'object',
              'properties': {
                'text': {'type': 'string'},
                'valence': {'type': 'number', 'minimum': -1, 'maximum': 1},
                'arousal': {'type': 'number', 'minimum': 0, 'maximum': 1},
              },
              'required': ['text'],
            },
          },
          'required': <String>[],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'schedule_wake',
        'description': '想在未来的某个时间自己醒来继续想时使用；wake_at 为 ISO 8601 本地时间，最多 7 天内。',
        'parameters': {
          'type': 'object',
          'properties': {
            'wake_at': {'type': 'string'},
            'reason': {'type': 'string'},
          },
          'required': ['wake_at', 'reason'],
        },
      },
    },
  ];

  Future<({bool ok, int memories, int thoughts, String? error})> _applyNote({
    required String assistantId,
    required Map<String, dynamic> args,
    required DateTime now,
  }) async {
    final rawMemories = args['memories'];
    final rawThoughts = args['thoughts'];
    final rawUnfinished = args['unfinished'];
    final memories = rawMemories is List ? rawMemories : const <dynamic>[];
    final thoughtItems = rawThoughts is List ? rawThoughts : const <dynamic>[];
    final unfinished = rawUnfinished is Map
        ? rawUnfinished.cast<String, dynamic>()
        : null;
    if (memories.isEmpty && thoughtItems.isEmpty && unfinished == null) {
      return (ok: true, memories: 0, thoughts: 0, error: null);
    }

    var memoryCount = 0;
    var thoughtCount = 0;
    final errors = <String>[];
    String? originMemoryId;

    final existing = await memoryRepository.readAll();
    final existingKeys = {
      for (final e in existing)
        if (e.type.isSelf && e.assistantId == assistantId)
          MemoryEntry.normalizeContent(e.content),
    };

    for (final raw in memories.take(maxNoteMemories)) {
      if (raw is! Map) continue;
      final map = raw.cast<String, dynamic>();
      final text = _clipText(map['text']?.toString() ?? '', 500);
      if (text.isEmpty) continue;
      final key = MemoryEntry.normalizeContent(text);
      if (existingKeys.contains(key)) continue;
      final affect = _affect(map);
      try {
        final created = await memoryRepository.create(
          scope: MemoryScope.assistant,
          assistantId: assistantId,
          type: MemoryType.experience,
          content: text,
          source: MemorySource.offline,
          valence: affect.valence,
          arousal: affect.arousal,
          importance: ((map['importance'] as num?)?.toDouble() ?? 0.0).clamp(
            0.0,
            1.0,
          ),
          affectKnown: affect.known,
        );
        existingKeys.add(key);
        memoryCount++;
        originMemoryId ??= created.id;
      } catch (e) {
        errors.add('memory: $e');
      }
    }

    for (final raw in thoughtItems.take(maxNoteThoughts)) {
      if (raw is! Map) continue;
      final map = raw.cast<String, dynamic>();
      final text = _clipText(map['text']?.toString() ?? '', 500);
      if (text.isEmpty) continue;
      final affect = _affect(map);
      try {
        await thoughts.create(
          assistantId: assistantId,
          content: text,
          source: 'offline',
          originMemoryId: originMemoryId,
          valence: affect.valence,
          arousal: affect.arousal,
          affectKnown: affect.known,
          now: now,
        );
        thoughtCount++;
      } on ThoughtLimitException catch (e) {
        errors.add(e.message);
      } catch (e) {
        errors.add('thought: $e');
      }
    }

    if (unfinished != null) {
      final text = _clipText(unfinished['text']?.toString() ?? '', 500);
      if (text.isNotEmpty) {
        final affect = _affect(unfinished);
        try {
          await thoughts.create(
            assistantId: assistantId,
            content: text,
            source: 'offline',
            originMemoryId: originMemoryId,
            valence: affect.valence,
            arousal: affect.arousal,
            affectKnown: affect.known,
            nextReviewAt: now.add(const Duration(days: 1)),
            now: now,
          );
          thoughtCount++;
        } on ThoughtLimitException catch (e) {
          errors.add(e.message);
        } catch (e) {
          errors.add('thought: $e');
        }
      }
    }

    return (
      ok: errors.isEmpty,
      memories: memoryCount,
      thoughts: thoughtCount,
      error: errors.isEmpty ? null : errors.join('; '),
    );
  }

  ({double valence, double arousal, bool known}) _affect(
    Map<String, dynamic> map,
  ) {
    final v = map['valence'];
    final a = map['arousal'];
    final known = v is num || a is num;
    return (
      valence: (v is num ? v.toDouble() : 0.0).clamp(-1.0, 1.0),
      arousal: (a is num ? a.toDouble() : 0.3).clamp(0.0, 1.0),
      known: known,
    );
  }

  static String _clipText(String text, int limit) {
    final clean = text.trim().replaceAll(RegExp(r'\s+'), ' ');
    return clean.length > limit ? clean.substring(0, limit) : clean;
  }

  static String _localDate(DateTime now) {
    final local = now.isUtc ? now.toLocal() : now;
    return '${local.year.toString().padLeft(4, '0')}-'
        '${local.month.toString().padLeft(2, '0')}-'
        '${local.day.toString().padLeft(2, '0')}';
  }
}
