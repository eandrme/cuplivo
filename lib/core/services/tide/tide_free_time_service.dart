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
import '../thoughts/thought_prompts.dart';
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

typedef TideFreeTimeTextSend =
    Future<String> Function({
      required ProviderConfig config,
      required String modelId,
      required String prompt,
      required Assistant assistant,
      required SettingsProvider settings,
      String? requestId,
      String? conversationId,
    });

/// Creates a one-shot scheduled task for an assistant-authored free-time
/// instruction. Implemented by HomeViewModel through ScheduledTasksService so
/// the service itself stays testable and never mutates native alarm state in
/// unit tests.
typedef TideSelfTaskScheduler =
    Future<({String id, DateTime at})> Function({
      required Assistant assistant,
      required Conversation conversation,
      required String title,
      required String instruction,
      required Duration delay,
    });

/// Set by the live HomeViewModel so the Thoughts page can trigger an immediate
/// debug run without depending on HomeViewModel's provider tree.
abstract final class TideFreeTimeTrigger {
  static Future<TideFreeTimeResult?> Function()? runNow;
}

typedef TideProactiveMessageSender =
    Future<void> Function({
      required Assistant assistant,
      required Conversation conversation,
      required String text,
      String? reason,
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
    this.sentProactive = false,
    this.scheduledTasks = 0,
    this.thoughtsMerged = 0,
    this.thoughtsSkipped = 0,
  });

  final String assistantId;
  final String conversationId;
  final int toolCalls;
  final int memoriesWritten;
  final int thoughtsWritten;
  final int reviewed;
  final DateTime? wokeAt;
  final String? error;
  final bool sentProactive;
  final int scheduledTasks;
  final int thoughtsMerged;
  final int thoughtsSkipped;

  bool get wroteAnything =>
      memoriesWritten > 0 ||
      thoughtsWritten > 0 ||
      thoughtsMerged > 0 ||
      reviewed > 0 ||
      sentProactive ||
      scheduledTasks > 0;
}

class _TideFreeStop implements Exception {
  const _TideFreeStop(this.reason);
  final String reason;
}

/// App-local free time: one bounded tool loop per idle period or due self-wake.
/// It reviews thoughts, writes self memories and new thoughts, chooses the
/// next pocket, can send one proactive message (quiet hours blocked), schedule
/// its own next wake and create one-shot self tasks. MCP work runs through
/// those scheduled tasks' normal chat tool stack, not directly here.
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
    TideFreeTimeTextSend? textSender,
    this.selfTaskScheduler,
    this.proactiveSender,
    DateTime Function()? clock,
  }) : _sender = sender ?? _defaultSend,
       _textSender = textSender ?? _defaultTextSend,
       _clock = clock ?? DateTime.now;

  /// Names owned by the Tide runner. Tool definitions outside this set are
  /// never part of a free-time session anymore.
  static const Set<String> localToolNames = {
    'thoughts',
    'review_thought',
    'choose_thoughts',
    'write_note',
    'schedule_wake',
    'send_proactive',
    'schedule_self_task',
  };

  static const Duration idleAfter = Duration(minutes: 30);
  static const int dailyMax = 3;
  static const int maxToolCalls = 12;
  static const Duration maxWallClock = Duration(minutes: 10);
  static const int maxNoteMemories = 10;
  static const int maxNoteThoughts = 2;
  static const int minSelfTaskDelayMinutes = 5;
  static const int maxSelfTaskDelayMinutes = 24 * 60;
  static const int maxPendingSelfTasks = 3;
  static const int maxSelfTaskTitleLength = 100;
  static const int maxSelfTaskInstructionLength = 2000;

  final ChatService chatService;
  final SettingsProvider settings;
  final AssistantProvider assistants;
  final MemoryRepository memoryRepository;
  final ThoughtRepository thoughts;
  final TideStateStore state;
  final Future<String> Function(Assistant assistant) memoryContextBuilder;
  final String Function() userNickname;
  final TideFreeTimeSend _sender;
  final TideFreeTimeTextSend _textSender;
  final TideSelfTaskScheduler? selfTaskScheduler;
  final TideProactiveMessageSender? proactiveSender;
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

  static Future<String> _defaultTextSend({
    required ProviderConfig config,
    required String modelId,
    required String prompt,
    required Assistant assistant,
    required SettingsProvider settings,
    String? requestId,
    String? conversationId,
  }) async {
    final result = await ChatApiService.generateMessage(
      config: config,
      modelId: modelId,
      messages: [
        {'role': 'user', 'content': prompt},
      ],
      reasoning: selectReasoningRequest(
        settings: settings,
        config: config,
        modelId: modelId,
        assistant: assistant,
      ),
      topP: assistant.topP,
      maxTokens: assistant.maxTokens,
      builtInToolMode: BuiltInToolMode.none,
      textOnly: true,
      skipImageParsing: true,
      requestId: requestId,
      conversationId: conversationId,
    );
    return result.text;
  }

  /// Attempts at most one free session. Returns null when it is not time yet,
  /// the daily cap is reached, no eligible conversation exists, or another
  /// session is already running.
  ///
  /// Eligibility reuses care's owner rule: a non-group, non-temporary
  /// conversation whose fixed assistant still exists. Only one session runs
  /// per idle period; after it finishes, the idle clock restarts from now.
  Future<TideFreeTimeResult?> maybeRun({bool force = false}) async {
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
      if (!force && countToday >= dailyMax) return null;

      final lastActivity = all
          .map((c) => c.updatedAt.toUtc())
          .reduce((a, b) => a.isAfter(b) ? a : b);
      final lastFree = await state.readLastFreeAt();

      if (!force) {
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
      }
      final conversation = eligibleConversations.first;
      return await _runAndCount(
        conversation: conversation,
        assistant: assistantById[conversation.assistantId!]!,
        wakeReason: null,
        today: today,
        countToday: countToday,
        count: !force,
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
    bool count = true,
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
      if (count) {
        // Count attempts, including failures, so a broken provider cannot spin
        // the daily counter forever.
        await state.writeFreeStats(today, countToday + 1);
        await state.writeLastFreeAt(now);
      }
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

    final activity = <String>[];
    var toolCalls = 0;
    var memoriesWritten = 0;
    var thoughtsWritten = 0;
    var thoughtsMerged = 0;
    var thoughtsSkipped = 0;
    var reviewed = 0;
    var sentProactive = false;
    var scheduledTasks = 0;
    DateTime? wokeAt;
    final started = _clock();
    final assistantId = assistant.id;

    Future<String> mergeCall(String prompt, String requestId) => _textSender(
      config: config,
      modelId: modelId,
      prompt: prompt,
      assistant: assistant,
      settings: settings,
      requestId: requestId,
      conversationId: conversation.id,
    );

    Future<Object?> handleLocalTool(
      String name,
      Map<String, dynamic> args,
    ) async {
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
            mergeCall: mergeCall,
          );
          memoriesWritten += outcome.memories;
          thoughtsWritten += outcome.thoughts;
          thoughtsMerged += outcome.merged;
          thoughtsSkipped += outcome.skipped;
          return jsonEncode({
            'ok': outcome.ok,
            'memories': outcome.memories,
            'thoughts': outcome.thoughts,
            'thoughts_merged': outcome.merged,
            'thoughts_skipped': outcome.skipped,
            if (outcome.error != null) 'error': outcome.error,
          });
        case 'schedule_wake':
          final rawAt = (args['wake_at'] ?? '').toString().trim();
          final reason = (args['reason'] ?? '').toString().trim();
          final parsed = DateTime.tryParse(rawAt);
          if (parsed == null) {
            return jsonEncode({'ok': false, 'error': 'wake_at 需要 ISO 8601 时间'});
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
        case 'send_proactive':
          if (sentProactive) {
            return jsonEncode({'ok': false, 'error': '本次自由时间已经发过一条消息'});
          }
          final text = _messageText(args['text']?.toString() ?? '', 2000);
          if (text.length < 2) {
            return jsonEncode({'ok': false, 'error': 'text 不能为空'});
          }
          if (_isQuietHours(_clock())) {
            return jsonEncode({
              'ok': false,
              'error':
                  '现在是安静时段（23:30–07:00），不要发消息；可以写进记忆，或 schedule_wake 等到早上。',
            });
          }
          final sender = proactiveSender;
          if (sender == null) {
            return jsonEncode({'ok': false, 'error': '主动消息当前不可用'});
          }
          final reason = (args['reason'] ?? '').toString().trim();
          try {
            await sender(
              assistant: assistant,
              conversation: conversation,
              text: text,
              reason: reason.isEmpty ? null : reason,
            );
            sentProactive = true;
            return jsonEncode({'ok': true, 'sent': true});
          } catch (e) {
            return jsonEncode({'ok': false, 'error': '发送失败：$e'});
          }
        case 'schedule_self_task':
          final scheduler = selfTaskScheduler;
          if (scheduler == null) {
            return jsonEncode({'ok': false, 'error': '自排任务当前不可用'});
          }
          final delayMinutes = (args['delay_minutes'] as num?)?.toInt() ?? 0;
          if (delayMinutes < minSelfTaskDelayMinutes ||
              delayMinutes > maxSelfTaskDelayMinutes) {
            return jsonEncode({
              'ok': false,
              'error':
                  'delay_minutes 需在 $minSelfTaskDelayMinutes–$maxSelfTaskDelayMinutes 之间',
            });
          }
          final title = _clipText(
            args['title']?.toString() ?? '',
            maxSelfTaskTitleLength,
          );
          if (title.isEmpty) {
            return jsonEncode({'ok': false, 'error': 'title 不能为空'});
          }
          final instructionRaw = (args['instruction']?.toString() ?? '').trim();
          if (instructionRaw.isEmpty) {
            return jsonEncode({'ok': false, 'error': 'instruction 不能为空'});
          }
          final instruction =
              instructionRaw.length > maxSelfTaskInstructionLength
              ? instructionRaw.substring(0, maxSelfTaskInstructionLength)
              : instructionRaw;
          try {
            final booked = await scheduler(
              assistant: assistant,
              conversation: conversation,
              title: title,
              instruction: instruction,
              delay: Duration(minutes: delayMinutes),
            );
            scheduledTasks++;
            return jsonEncode({
              'ok': true,
              'task_id': booked.id,
              'run_at': booked.at.toIso8601String(),
            });
          } catch (e) {
            return jsonEncode({'ok': false, 'error': '排任务失败：$e'});
          }
        default:
          return jsonEncode({'ok': false, 'error': '未知工具：$name'});
      }
    }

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
        final result = await handleLocalTool(name, args);
        activity.add(_activityLine(name, args, result));
        return result;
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

    try {
      if (activity.isEmpty) {
        await state.writeDigest(assistant.id, '');
      } else {
        final digest = '${_stamp(_clock())} 自由时间：\n${activity.join('\n')}';
        await state.writeDigest(
          assistant.id,
          digest.length > 1600 ? '${digest.substring(0, 1599)}…' : digest,
        );
      }
    } catch (e) {
      debugPrint('[TideFree] digest save failed: $e');
    }

    try {
      await state.writeLastFreeRun(assistant.id, {
        'assistantId': assistant.id,
        'conversationId': conversation.id,
        'tools': localToolNames.toList()..sort(),
        'toolCalls': toolCalls,
        'memories': memoriesWritten,
        'thoughts': thoughtsWritten,
        'thoughtsMerged': thoughtsMerged,
        'thoughtsSkipped': thoughtsSkipped,
        'reviewed': reviewed,
        'sentProactive': sentProactive,
        'scheduledTasks': scheduledTasks,
        if (error != null) 'error': error,
      });
    } catch (e) {
      debugPrint('[TideFree] last-run save failed: $e');
    }

    return TideFreeTimeResult(
      assistantId: assistant.id,
      conversationId: conversation.id,
      toolCalls: toolCalls,
      memoriesWritten: memoriesWritten,
      thoughtsWritten: thoughtsWritten,
      thoughtsMerged: thoughtsMerged,
      thoughtsSkipped: thoughtsSkipped,
      reviewed: reviewed,
      wokeAt: wokeAt,
      error: error,
      sentProactive: sentProactive,
      scheduledTasks: scheduledTasks,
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

    String lastDigest = '';
    String taskDigest = '';
    try {
      lastDigest = (await state.readDigest(assistant.id)).trim();
      taskDigest = (await state.readTaskDigest(assistant.id)).trim();
    } catch (_) {
      // Debug/activity context is best-effort.
    }

    final prompt = StringBuffer()
      ..writeln(
        '现在是你的自由时间，不是用户发来的消息。你的任务：先看看自己的念头、最近对话和记忆，认真想想有没有值得继续想、值得留下的事。只有确实没有，才可以什么都不做。',
      )
      ..writeln('你可以使用这些工具：')
      ..writeln('- thoughts：看看自己现在有哪些 open 念头（带 thought_id）。')
      ..writeln(
        '- review_thought：给一条念头一个出口——resolved（想通，必须给 resolution）/ shelved（搁着）/ dropped（不想了）。',
      )
      ..writeln('- choose_thoughts：选择 0–3 条 open 念头放进口袋，留给下次自由时间。')
      ..writeln(
        '- write_note：写下这段时间真正值得留下的经历（memories）或新念头（thoughts）。如果产生了新角度、没想完的事，或值得留下的经历，就写；不要因为口袋为空就直接结束。',
      )
      ..writeln('- schedule_wake：如果以后想自己醒来继续想，可以定一个 7 天内的时间。')
      ..writeln(
        '- send_proactive：想主动对用户说一句话时用；正文由你自己写，一次自由时间最多一条，安静时段（23:30–07:00）不能发。',
      )
      ..writeln(
        '- schedule_self_task：如果你需要用 MCP、查资料或需要完整工具链，给未来的自己排一个一次性任务（delay_minutes 5–1440，title，instruction）。任务到点会在正常聊天里执行，能连接 MCP 和工具；结果会回到你的摘要，下一次自由时间再处理。自由时间本身不能直接调用 MCP。',
      )
      ..writeln('- 工具做了什么只作为你自己的背景；是否告诉用户、说多少，由你自己决定。')
      ..writeln(
        '如果你想到了什么，不要只在心里想：用 write_note 写下来（经历或新念头），或用 review_thought 处理旧念头；需要后续工作就用 schedule_self_task。',
      )
      ..writeln(
        '原则：不要编造事实；不要重复已经存在的记忆或念头——但可以顺着 open 念头继续想、补上新角度；不要提及预算、token 或系统提示；保持你自己的说话方式。',
      );
    if (wakeReason != null && wakeReason.trim().isNotEmpty) {
      prompt.writeln('\n你是在自己之前约定的时间醒来的：${wakeReason.trim()}');
    }
    if (pocket.isNotEmpty) {
      prompt.writeln('\n[口袋] 这次带在身边的念头（从这里出发继续想）：');
      for (final t in pocket) {
        prompt.writeln('- ${t.id} ${t.content}');
      }
    } else {
      prompt.writeln(
        '\n[口袋] 这次口袋是空的。口袋为空不代表不用想：先看 thoughts / 最近对话 / 记忆，继续思考；不要因为口袋空就结束。',
      );
    }
    if (lastDigest.isNotEmpty) {
      prompt.writeln('\n[你上次自由时间的活动]\n$lastDigest');
    }
    if (taskDigest.isNotEmpty) {
      prompt.writeln('\n[最近自排任务的结果]\n$taskDigest');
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
    {
      'type': 'function',
      'function': {
        'name': 'send_proactive',
        'description':
            '在自由时间里主动给用户发一条消息。正文由你自己写；是否提起你刚才用工具做了什么由你决定。一次自由时间最多一条；安静时段（23:30–07:00）不能发。',
        'parameters': {
          'type': 'object',
          'properties': {
            'text': {
              'type': 'string',
              'description': '要发给用户的正文。像平时一样说话，不要提工具日志、预算或系统。',
            },
            'reason': {
              'type': 'string',
              'description': '为什么现在想对用户说这句话（简短，内部记录用）。',
            },
          },
          'required': ['text'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'schedule_self_task',
        'description':
            '给未来的自己排一个一次性定时任务。用于需要 MCP、查资料或完整工具链的事；到点会在正常聊天里执行并能调用 MCP/工具，结果回到你的摘要。free time 不能直接调用 MCP。delay_minutes 5–1440。',
        'parameters': {
          'type': 'object',
          'properties': {
            'delay_minutes': {'type': 'integer', 'minimum': 5, 'maximum': 1440},
            'title': {'type': 'string', 'description': '任务标题，简短，最多 100 字。'},
            'instruction': {
              'type': 'string',
              'description': '给未来自己的任务指令，要自包含，最多 2000 字。',
            },
          },
          'required': ['delay_minutes', 'title', 'instruction'],
        },
      },
    },
  ];

  Future<
    ({
      bool ok,
      int memories,
      int thoughts,
      int merged,
      int skipped,
      String? error,
    })
  >
  _applyNote({
    required String assistantId,
    required Map<String, dynamic> args,
    required DateTime now,
    required Future<String> Function(String prompt, String requestId) mergeCall,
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
      return (
        ok: true,
        memories: 0,
        thoughts: 0,
        merged: 0,
        skipped: 0,
        error: null,
      );
    }

    var memoryCount = 0;
    var thoughtCount = 0;
    var mergedCount = 0;
    var skippedCount = 0;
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

    final proposed =
        <
          ({
            String text,
            double valence,
            double arousal,
            bool affectKnown,
            DateTime? nextReviewAt,
          })
        >[];
    for (final raw in thoughtItems.take(maxNoteThoughts)) {
      if (raw is! Map) continue;
      final map = raw.cast<String, dynamic>();
      final text = _clipText(map['text']?.toString() ?? '', 500);
      if (text.isEmpty) continue;
      final affect = _affect(map);
      proposed.add((
        text: text,
        valence: affect.valence,
        arousal: affect.arousal,
        affectKnown: affect.known,
        nextReviewAt: null,
      ));
    }
    if (unfinished != null) {
      final text = _clipText(unfinished['text']?.toString() ?? '', 500);
      if (text.isNotEmpty) {
        final affect = _affect(unfinished);
        proposed.add((
          text: text,
          valence: affect.valence,
          arousal: affect.arousal,
          affectKnown: affect.known,
          nextReviewAt: now.add(const Duration(days: 1)),
        ));
      }
    }

    if (proposed.isNotEmpty) {
      // Only ask the model to merge when an existing open thought shares at
      // least one token. With no candidates the deterministic create path is
      // already enough, and a call would only waste tokens.
      final candidateMap = <String, ThoughtEntry>{};
      for (final item in proposed) {
        for (final candidate in await thoughts.similarOpen(
          assistantId: assistantId,
          content: item.text,
          limit: 5,
        )) {
          candidateMap[candidate.id] = candidate;
        }
      }

      var decisions =
          <int, ({String action, String? targetId, String? mergedContent})>{};
      if (candidateMap.isNotEmpty) {
        final itemsText = [
          for (var i = 0; i < proposed.length; i++)
            '[${i + 1}] ${proposed[i].text}',
        ].join('\n');
        final entriesText = [
          for (final candidate in candidateMap.values)
            '- ${candidate.id} ${candidate.content}',
        ].join('\n');
        final prompt = ThoughtPrompts.buildMergePrompt(
          lang: settings.resolvedMemoryPromptLang,
          items: itemsText,
          entries: entriesText,
        );
        try {
          final raw = await mergeCall(
            prompt,
            'tide-thought-merge-$assistantId-${now.microsecondsSinceEpoch}',
          );
          decisions = _parseThoughtDecisions(raw, candidateMap.keys.toSet());
        } catch (e) {
          debugPrint('[TideFree] thought merge failed: $e');
        }
      }

      for (var i = 0; i < proposed.length; i++) {
        final item = proposed[i];
        final decision = decisions[i + 1];
        if (decision != null && decision.action == 'SKIP') {
          skippedCount++;
          continue;
        }
        if (decision != null &&
            decision.action == 'MERGE' &&
            decision.targetId != null) {
          final target = candidateMap[decision.targetId!];
          if (target != null) {
            final merged = _clipText(
              decision.mergedContent ?? target.content,
              500,
            );
            try {
              await thoughts.updateContent(
                id: target.id,
                assistantId: assistantId,
                content: merged,
                now: now,
              );
              mergedCount++;
              continue;
            } catch (e) {
              errors.add('thought merge: $e');
            }
          }
        }
        try {
          await thoughts.create(
            assistantId: assistantId,
            content: item.text,
            source: 'offline',
            originMemoryId: originMemoryId,
            valence: item.valence,
            arousal: item.arousal,
            affectKnown: item.affectKnown,
            nextReviewAt: item.nextReviewAt,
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
      merged: mergedCount,
      skipped: skippedCount,
      error: errors.isEmpty ? null : errors.join('; '),
    );
  }

  /// Parses the JSON returned by the thought merge prompt. Invalid entries
  /// are ignored, which degrades to SQLite-free deterministic create/dedupe.
  Map<int, ({String action, String? targetId, String? mergedContent})>
  _parseThoughtDecisions(String raw, Set<String> candidateIds) {
    var text = raw.trim();
    final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(text);
    if (fence != null) text = fence.group(1)!.trim();
    final start = text.indexOf('{');
    final end = text.lastIndexOf('}');
    if (start < 0 || end <= start) return {};
    try {
      final decoded = jsonDecode(text.substring(start, end + 1));
      if (decoded is! Map) return {};
      final rawResults = decoded['results'];
      if (rawResults is! List) return {};
      final out =
          <int, ({String action, String? targetId, String? mergedContent})>{};
      for (final rawItem in rawResults) {
        if (rawItem is! Map) continue;
        final rawIndex = rawItem['index'];
        final index = rawIndex is num
            ? rawIndex.toInt()
            : int.tryParse('$rawIndex');
        if (index == null || index < 1) continue;
        final action = (rawItem['action'] ?? '')
            .toString()
            .trim()
            .toUpperCase();
        final targetId = rawItem['targetId']?.toString().trim();
        final merged = rawItem['mergedContent']?.toString().trim();
        if (action == 'MERGE') {
          if (targetId == null ||
              !candidateIds.contains(targetId) ||
              merged == null ||
              merged.isEmpty) {
            continue;
          }
          out[index] = (
            action: 'MERGE',
            targetId: targetId,
            mergedContent: merged,
          );
        } else if (action == 'SKIP') {
          out[index] = (action: 'SKIP', targetId: null, mergedContent: null);
        } else if (action == 'NEW') {
          out[index] = (action: 'NEW', targetId: null, mergedContent: null);
        }
      }
      return out;
    } catch (_) {
      return {};
    }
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

  static String _activityLine(
    String name,
    Map<String, dynamic> args,
    Object? result,
  ) {
    final arg = _digestText(jsonEncode(args), 100);
    final resultText = result is String ? result : (result?.toString() ?? '');
    final res = _digestText(resultText, 240);
    return '- $name($arg) → $res';
  }

  static String _digestText(String text, int limit) {
    final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (flat.length <= limit) return flat;
    return '${flat.substring(0, limit - 1)}…';
  }

  static String _messageText(String text, int limit) {
    final clean = text.trim();
    return clean.length > limit ? clean.substring(0, limit) : clean;
  }

  static bool _isQuietHours(DateTime now) {
    final local = now.isUtc ? now.toLocal() : now;
    final minute = local.hour * 60 + local.minute;
    return minute >= 23 * 60 + 30 || minute < 7 * 60;
  }

  static String _stamp(DateTime at) {
    final local = at.isUtc ? at.toLocal() : at;
    String two(int value) => value.toString().padLeft(2, '0');
    return '${local.year.toString().padLeft(4, '0')}-${two(local.month)}-'
        '${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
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
