import '../../../support/business_test_harness.dart';

import 'package:Cuplivo/core/models/chat_message.dart';
import 'package:Cuplivo/core/providers/assistant_provider.dart';
import 'package:Cuplivo/core/providers/settings_provider.dart';
import 'package:Cuplivo/core/providers/tts_provider.dart';
import 'package:Cuplivo/core/providers/user_provider.dart';
import 'package:Cuplivo/features/home/controllers/stream_controller.dart'
    as stream_ctrl;
import 'package:Cuplivo/features/home/services/ask_user_interaction_service.dart';
import 'package:Cuplivo/features/home/services/tool_approval_service.dart';
import 'package:Cuplivo/features/chat/widgets/chat_message_widget.dart';
import 'package:Cuplivo/features/home/widgets/message_list_view.dart';
import 'package:Cuplivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:super_sliver_list/super_sliver_list.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets(
    'self-task trigger is hidden and the result is a collapsed completed-task card',
    (tester) async {
      final info = <String, dynamic>{
        'id': 'task-1',
        'title': '查天气',
        'prompt': '用 MCP 查明天天气',
      };
      final messages = [
        ChatMessage(
          id: 'trigger',
          role: 'user',
          conversationId: 'conversation-1',
          content: '（自由时间任务）',
          extras: {'tideSelfTask': info},
        ),
        ChatMessage(
          id: 'result',
          role: 'assistant',
          conversationId: 'conversation-1',
          content: '明天晴，适合出门。',
          extras: {'tideSelfTask': info},
        ),
      ];
      final scrollController = ScrollController();
      final listController = ListController();
      final processingFilesMessageId = ValueNotifier<String?>(null);
      addTearDown(scrollController.dispose);
      addTearDown(listController.dispose);
      addTearDown(processingFilesMessageId.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(
              create: (_) => SettingsProvider(createBusinessTestPreferences()),
            ),
            ChangeNotifierProvider(
              create: (_) => AssistantProvider(
                preferences: createBusinessTestPreferences(),
              ),
            ),
            ChangeNotifierProvider(
              create: (_) =>
                  UserProvider(preferences: createBusinessTestPreferences()),
            ),
            ChangeNotifierProvider(
              create: (_) =>
                  TtsProvider(preferences: createBusinessTestPreferences()),
            ),
            ChangeNotifierProvider(create: (_) => AskUserInteractionService()),
            ChangeNotifierProvider(create: (_) => ToolApprovalService()),
          ],
          child: MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: MessageListView(
                scrollController: scrollController,
                listController: listController,
                messages: messages,
                byGroup: const {},
                versionSelections: const {},
                reasoning: const <String, stream_ctrl.ReasoningData>{},
                reasoningSegments:
                    const <String, List<stream_ctrl.ReasoningSegmentData>>{},
                contentSplits: const <String, stream_ctrl.ContentSplitData>{},
                toolParts: const {},
                translations: const {},
                selecting: false,
                selectedItems: const {},
                dividerPadding: EdgeInsets.zero,
                processingFilesMessageId: processingFilesMessageId,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('（自由时间任务）'), findsNothing);
      expect(find.text('自由时间已完成任务'), findsOneWidget);
      expect(find.text('明天晴，适合出门。'), findsNothing);

      expect(find.byType(ChatMessageWidget), findsNothing);
      await tester.tap(find.text('自由时间已完成任务'));
      await tester.pumpAndSettle();
      final child = tester.widget<ChatMessageWidget>(
        find.byType(ChatMessageWidget),
      );
      expect(child.message.content, '明天晴，适合出门。');
    },
  );
}
