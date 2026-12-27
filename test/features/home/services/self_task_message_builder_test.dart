import 'dart:convert';

import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/features/home/services/message_builder_service.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _UnusedBuildContext extends Fake implements BuildContext {}

void main() {
  test('self-task trigger becomes system context, not user task content', () {
    final chat = ChatService();
    addTearDown(chat.dispose);
    final builder = MessageBuilderService(
      chatService: chat,
      contextProvider: _UnusedBuildContext(),
    );
    final info = <String, dynamic>{
      'id': 'task-1',
      'title': '查天气',
      'prompt': '用 MCP 查明天天气，然后告诉我。',
      'scheduledFor': '2026-12-27T08:00:00Z',
    };
    final trigger = ChatMessage(
      role: 'user',
      conversationId: 'c',
      content: '（自由时间任务）',
      extras: {'tideSelfTask': info},
    );
    final api = builder.buildApiMessages(
      messages: [trigger],
      versionSelections: const {},
      currentConversation: null,
    );
    final systemIndex = api.indexWhere(
      (message) =>
          message['role'] == 'system' &&
          '${message['content']}'.contains('查天气'),
    );
    final userIndex = api.indexWhere((message) => message['role'] == 'user');
    expect(systemIndex, greaterThanOrEqualTo(0));
    expect(userIndex, greaterThan(systemIndex));
    expect(api[userIndex]['content'], '（自由时间任务）');
    final userContents = [
      for (final message in api)
        if (message['role'] == 'user') '${message['content']}',
    ];
    expect(userContents.join(), isNot(contains('MCP')));
    expect('${api[systemIndex]['content']}', contains('不是用户发来的消息'));
    expect(jsonEncode(api), contains('用 MCP 查明天天气'));
  });

  test(
    'older self-task triggers are not re-injected after a newer user turn',
    () {
      final chat = ChatService();
      addTearDown(chat.dispose);
      final builder = MessageBuilderService(
        chatService: chat,
        contextProvider: _UnusedBuildContext(),
      );
      final trigger = ChatMessage(
        role: 'user',
        conversationId: 'c',
        content: '（自由时间任务）',
        extras: {
          'tideSelfTask': {
            'id': 'task-1',
            'title': '查天气',
            'prompt': '用 MCP 查明天天气',
          },
        },
      );
      final assistant = ChatMessage(
        role: 'assistant',
        conversationId: 'c',
        content: '查到了。',
      );
      final newer = ChatMessage(
        role: 'user',
        conversationId: 'c',
        content: '谢谢',
      );
      final api = builder.buildApiMessages(
        messages: [trigger, assistant, newer],
        versionSelections: const {},
        currentConversation: null,
      );
      expect(
        api.where(
          (message) =>
              message['role'] == 'system' &&
              '${message['content']}'.contains('查天气'),
        ),
        isEmpty,
      );
      expect(jsonEncode(api), isNot(contains('用 MCP 查明天天气')));
    },
  );
}
