import '../../core/services/subagent/delegation.dart';
import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';
import '../../core/database/generation_run.dart';
import '../../core/models/chat_input_data.dart';
import '../../core/models/conversation.dart';
import '../../core/models/conversation_mcp_settings.dart';
import '../../core/models/workspace_binding.dart';
import '../../core/models/chat_message.dart';
import '../../core/models/scheduled_task.dart';
import '../../core/providers/assistant_provider.dart';
import '../../core/providers/settings_provider.dart';
import '../../core/providers/mcp_provider.dart';
import '../../core/providers/workspace_provider.dart';
import '../../core/providers/world_book_provider.dart';
import '../../core/services/chat/chat_service.dart';
import '../../core/services/chat/document_text_extractor.dart';
import '../../core/services/scheduled_tasks_service.dart';
import '../../core/services/thoughts/tide_state_store.dart';
import '../home/controllers/chat_actions.dart';
import '../home/controllers/home_view_model.dart';
import '../home/services/ask_user_interaction_service.dart';
import '../home/services/tool_approval_service.dart';

Future<Map<String, Object?>> runScheduledTask(
  BuildContext context,
  HomeViewModel viewModel,
  ScheduledTask task,
  ScheduledRunCancellation cancellation,
  Future<void> Function(String) onConversation,
) async {
  final assistants = context.read<AssistantProvider>();
  final settings = context.read<SettingsProvider>();
  final mcp = context.read<McpProvider>();
  final workspaces = context.read<WorkspaceProvider>();
  final books = context.read<WorldBookProvider>();
  final chat = context.read<ChatService>();
  final approvals = context.read<ToolApprovalService>();
  final questions = context.read<AskUserInteractionService>();
  TideStateStore? tideState;
  try {
    tideState = context.read<TideStateStore>();
  } catch (_) {
    // Headless/test harnesses may omit the Tide state provider.
  }
  final selfTask =
      task.origin == ScheduledTaskOrigin.assistant &&
      task.mode != ScheduledTaskMode.regenerate;
  await Future.wait([
    settings.loaded,
    mcp.loaded,
    assistants.loaded,
    workspaces.loaded,
    books.initialize(),
    chat.init(),
  ]);
  await mcp.workspaceRuntime?.initialization;
  await mcp.workspaceRuntime?.refresh();
  cancellation.check();
  final assistant = assistants.getById(task.assistantId);
  if (assistant == null) throw StateError('assistant_missing');
  Conversation? targetConversation;
  if (task.mode != ScheduledTaskMode.newChat) {
    targetConversation = chat.getConversation(task.conversationId ?? '');
    if (targetConversation == null ||
        chat.isTemporaryConversation(targetConversation.id) ||
        targetConversation.assistantId != assistant.id) {
      throw StateError('conversation_missing');
    }
  }
  final workspaceId = targetConversation == null
      ? assistant.defaultWorkspaceId
      : WorkspaceBinding.fromExtras(targetConversation.extras).workspaceId;
  if (workspaceId != null) {
    if (workspaces.byId(workspaceId) == null) {
      throw StateError('workspace_missing');
    }
    if (mcp.workspaceRuntime?.lastStatus?.ready != true) {
      throw StateError('workspace_unavailable');
    }
  }
  final modelOverride = task.modelProvider != null && task.modelId != null
      ? (providerKey: task.modelProvider!, modelId: task.modelId!)
      : null;
  if (modelOverride != null) {
    final config = settings.getProviderConfig(modelOverride.providerKey);
    if (!config.enabled || !config.isModelEnabled(modelOverride.modelId)) {
      throw StateError('model_missing');
    }
  }
  for (final id in ConversationMcpSettings.effectiveServerIds(
    assistant,
    targetConversation,
  )) {
    cancellation.check();
    final server = mcp.getById(id);
    if (server == null || !server.enabled) continue;
    if (server.followConversationWorkspace) {
      await mcp.discoverWorkspaceTools((
        serverId: id,
        workspaceId: workspaceId,
      ), refresh: true);
      continue;
    }
    await mcp.connect(id);
    cancellation.check();
    // connect() starts tool discovery without waiting for the cached snapshot.
    final toolsReady = mcp.isConnected(id) && await mcp.refreshTools(id);
    cancellation.check();
    if (!toolsReady) {
      throw StateError('mcp_unavailable: ${server.name}');
    }
  }
  cancellation.check();
  if (targetConversation != null &&
      chat.getConversation(targetConversation.id)?.assistantId !=
          assistant.id) {
    throw StateError('conversation_missing');
  }
  final conversation =
      targetConversation ??
      await chat.createConversation(
        title: task.name,
        assistantId: assistant.id,
        activate: false,
      );
  await onConversation(conversation.id);
  cancellation.check();
  void onStarted(String messageId) {
    cancellation.onCancel = () => ChatActions.cancelActiveGenerationFor(
      conversation.id,
      expectedMessageId: messageId,
    );
    if (cancellation.cancelled) unawaited(cancellation.cancel());
  }

  final ChatActionResult result;
  if (task.mode == ScheduledTaskMode.regenerate) {
    final message = await chat.chatRepositoryOrNull?.getMessage(
      task.messageId ?? '',
    );
    cancellation.check();
    if (message == null ||
        message.conversationId != conversation.id ||
        message.role != 'user') {
      throw StateError('message_missing');
    }
    result = await viewModel.regenerateScheduledMessage(
      message: message,
      conversation: conversation,
      assistant: assistant,
      modelOverride: modelOverride,
      onGenerationStarted: onStarted,
      scheduledNotify: task.notify,
      scheduledPreview: task.showPreview,
    );
  } else {
    final input = selfTask
        ? ChatInputData(
            // Only a trigger marker goes in the user turn. The task prompt
            // travels in extras and is injected as system context by the
            // message builder, so the model does not treat its own task as a
            // user message.
            text: '（自由时间任务）',
            messageExtras: {
              'tideSelfTask': {
                'id': task.id,
                'title': task.name,
                'prompt': task.prompt,
                'scheduledFor': DateTime.now().toUtc().toIso8601String(),
              },
            },
          )
        : ChatInputData(text: task.prompt);
    result = await viewModel.sendScheduledMessage(
      input: input,
      conversation: conversation,
      assistant: assistant,
      modelOverride: modelOverride,
      onGenerationStarted: onStarted,
      scheduledNotify: selfTask ? false : task.notify,
      scheduledPreview: selfTask ? false : task.showPreview,
    );
  }
  if (cancellation.cancelled) await cancellation.cancel();
  cancellation.check();
  if (!result.success) {
    final error = result.errorMessage ?? 'generation_failed';
    throw AttachmentReadError.fromMessage(error) ?? StateError(error);
  }
  final repository = chat.chatRepositoryOrNull!;
  final runId = result.generationRunId;
  if (runId == null) throw StateError('generation_run_missing');
  final deadline = DateTime.now().add(const Duration(minutes: 9));
  while (true) {
    cancellation.check();
    final run = await repository.getGenerationRun(runId);
    if (run == null) throw StateError('generation_run_missing');
    if (run.state.isTerminal) {
      final message = await repository.getMessage(result.assistantMessage!.id);
      final preview = (message?.content ?? '').characters.take(200).toString();
      final outcome = {
        'conversationId': conversation.id,
        'status': run.state == GenerationRunState.completed
            ? 'completed'
            : 'failed',
        'preview': preview,
        if (run.errorCode != null) 'error': run.errorCode,
      };
      if (selfTask) {
        await _recordSelfTaskResult(
          state: tideState,
          task: task,
          assistantId: assistant.id,
          message: message,
          completed: run.state == GenerationRunState.completed,
          preview: preview,
          error: run.errorCode,
          chat: chat,
        );
      }
      return outcome;
    }
    // Preserve tool approval rules. Unattended runs cannot answer for the user.
    if (approvals.pendingRequests.any(
          (r) =>
              r.conversationId == conversation.id ||
              (r.conversationId != null &&
                  chat
                          .getConversation(r.conversationId!)
                          ?.subagent?['parent'] ==
                      conversation.id),
        ) ||
        questions.pendingRequests.values.any(
          (r) => r.conversationId == conversation.id,
        )) {
      throw StateError('user_interaction_required');
    }
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('execution_timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
}

Future<void> _recordSelfTaskResult({
  required TideStateStore? state,
  required ScheduledTask task,
  required String assistantId,
  required ChatMessage? message,
  required bool completed,
  required String preview,
  required String? error,
  required ChatService chat,
}) async {
  if (state == null) return;
  final toolNames = <String>{};
  if (message != null) {
    for (final event in chat.getToolEventsForMessage(message)) {
      final name = (event['name'] ?? '').toString().trim();
      if (name.isNotEmpty) toolNames.add(name);
    }
  }
  final local = DateTime.now();
  String two(int value) => value.toString().padLeft(2, '0');
  final stamp =
      '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
  final prompt = task.prompt.trim();
  final buffer = StringBuffer()
    ..writeln('$stamp 自排任务「${task.name}」${completed ? '完成' : '失败'}');
  if (prompt.isNotEmpty) {
    buffer.writeln(
      '指令：${prompt.length > 240 ? '${prompt.substring(0, 240)}…' : prompt}',
    );
  }
  if (toolNames.isNotEmpty) buffer.writeln('工具：${toolNames.join('、')}');
  if (preview.trim().isNotEmpty) buffer.writeln('结果：${preview.trim()}');
  if (!completed && (error ?? '').trim().isNotEmpty) {
    buffer.writeln('错误：${error!.trim()}');
  }
  try {
    await state.appendTaskDigest(assistantId, buffer.toString().trim());
  } catch (_) {
    // Digest is disposable context; never fail a delivered task over it.
  }
}
