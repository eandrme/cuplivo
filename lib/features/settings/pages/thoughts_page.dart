import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/assistant.dart';
import '../../../core/models/memory_entry.dart';
import '../../../core/models/thought_entry.dart';
import '../../../core/providers/assistant_provider.dart';
import '../../../core/providers/memory_provider_v2.dart';
import '../../../core/services/thoughts/thought_repository.dart';
import '../../../core/services/thoughts/tide_state_store.dart';
import '../../../core/services/tide/tide_free_time_service.dart';

/// Tide's thoughts page: per-assistant open thoughts, archive and pocket.
///
/// Status exits are still model-driven in free time; this page lets the user
/// look at them and, when they want, close or restore one by hand.
class ThoughtsPage extends StatefulWidget {
  const ThoughtsPage({super.key});

  @override
  State<ThoughtsPage> createState() => _ThoughtsPageState();
}

class _ThoughtsPageState extends State<ThoughtsPage> {
  String? _assistantId;
  List<ThoughtEntry> _open = const [];
  List<ThoughtEntry> _archive = const [];
  List<ThoughtEntry> _pocket = const [];
  List<MemoryEntry> _selfMemories = const [];
  bool _freeEnabled = true;
  bool _loading = true;
  bool _runningNow = false;
  Map<String, dynamic> _lastRun = const {};
  String _taskDigest = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final assistants = context.read<AssistantProvider>();
      setState(() {
        _assistantId =
            assistants.currentAssistantId ??
            (assistants.chatAssistants.isEmpty
                ? null
                : assistants.chatAssistants.first.id);
      });
      _load();
    });
  }

  Future<void> _load() async {
    final assistantId = _assistantId;
    if (assistantId == null) {
      setState(() {
        _open = const [];
        _archive = const [];
        _pocket = const [];
        _selfMemories = const [];
        _lastRun = const {};
        _taskDigest = '';
        _loading = false;
      });
      return;
    }
    final repo = context.read<ThoughtRepository>();
    final memoryRepository = context.read<MemoryProviderV2>().repository;
    final state = context.read<TideStateStore>();
    final freeEnabled = await state.readFreeEnabled();
    final lastRun = await state.readLastFreeRun(assistantId);
    final taskDigest = await state.readTaskDigest(assistantId);
    try {
      final open = await repo.openForAssistant(assistantId);
      final all = await repo.listForAssistant(assistantId);
      final pocket = await repo.pocketFor(assistantId);
      final self =
          (await memoryRepository.readAll())
              .where(
                (m) =>
                    m.type.isSelf &&
                    m.assistantId == assistantId &&
                    m.isVisible,
              )
              .toList()
            ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      if (!mounted) return;
      setState(() {
        _open = open;
        _archive = all
            .where((t) => t.status != ThoughtStatus.open)
            .toList(growable: false);
        _pocket = pocket;
        _selfMemories = self;
        _freeEnabled = freeEnabled;
        _lastRun = lastRun;
        _taskDigest = taskDigest;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('读取念头失败：$e')));
    }
  }

  Future<void> _runNow() async {
    if (_runningNow) return;
    final trigger = TideFreeTimeTrigger.runNow;
    if (trigger == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('自由时间当前没有运行中的主页面')));
      return;
    }
    setState(() => _runningNow = true);
    try {
      final result = await trigger();
      if (!mounted) return;
      await _load();
      if (!mounted) return;
      final message = result == null
          ? '没有可运行的自由时间（检查开关、是否已有一次在运行、是否有可用会话）'
          : '自由时间已运行：工具 ${result.toolCalls} 次，念头 '
                '${result.thoughtsWritten} 条，自排任务 ${result.scheduledTasks} 个'
                '${result.error == null ? '' : '，错误：${result.error}'}';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    } finally {
      if (mounted) setState(() => _runningNow = false);
    }
  }

  Future<void> _review(ThoughtEntry thought, ThoughtStatus target) async {
    String? resolution;
    if (target == ThoughtStatus.resolved) {
      final controller = TextEditingController();
      resolution = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('想通了什么？'),
          content: TextField(
            controller: controller,
            autofocus: true,
            maxLines: 3,
            decoration: const InputDecoration(hintText: '写一句具体的结论，会变成一条经历记忆。'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
              child: const Text('确定'),
            ),
          ],
        ),
      );
      controller.dispose();
      if (resolution == null || resolution.isEmpty) return;
    }
    if (!mounted) return;
    try {
      await context.read<ThoughtRepository>().review(
        id: thought.id,
        assistantId: thought.assistantId,
        target: target,
        resolution: resolution,
        reason: target == ThoughtStatus.dropped ? 'manual' : null,
      );
      await _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('处理念头失败：$e')));
    }
  }

  Future<void> _createThought() async {
    final assistantId = _assistantId;
    if (assistantId == null) return;
    final controller = TextEditingController();
    final content = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新念头'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 3,
          decoration: const InputDecoration(hintText: '此刻真正盘旋在心里的一个念头。'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
            child: const Text('留下'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (content == null || content.isEmpty) return;
    if (!mounted) return;
    try {
      await context.read<ThoughtRepository>().create(
        assistantId: assistantId,
        content: content,
        source: 'manual',
      );
      await _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('留下念头失败：$e')));
    }
  }

  Future<void> _restore(ThoughtEntry thought) async {
    try {
      await context.read<ThoughtRepository>().restore(
        id: thought.id,
        assistantId: thought.assistantId,
      );
      await _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('恢复念头失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final assistants = context.watch<AssistantProvider>().chatAssistants;
    final selected = assistants.where((a) => a.id == _assistantId).firstOrNull;
    final assistantName =
        selected?.name ?? (assistants.isEmpty ? '（还没有助手）' : '选择助手');
    return Scaffold(
      backgroundColor: cs.surface,
      appBar: AppBar(
        title: const Text('念头'),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
      ),
      floatingActionButton: _assistantId == null || _loading
          ? null
          : FloatingActionButton(
              onPressed: _createThought,
              tooltip: '新念头',
              child: const Icon(Icons.add),
            ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          if (assistants.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: DropdownButton<String>(
                isExpanded: true,
                value: _assistantId,
                items: [
                  for (final Assistant a in assistants)
                    DropdownMenuItem(value: a.id, child: Text(a.name)),
                ],
                onChanged: (id) {
                  if (id == null) return;
                  setState(() {
                    _assistantId = id;
                    _loading = true;
                  });
                  _load();
                },
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(assistantName, style: TextStyle(color: cs.onSurface)),
            ),
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 8),
            child: SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('空闲时自动进入自由时间'),
              subtitle: const Text(
                '约 30 分钟无对话或到自醒时间时，安静地想一想、写点记忆或念头；每天最多 3 次。',
              ),
              value: _freeEnabled,
              onChanged: (value) async {
                setState(() => _freeEnabled = value);
                await context.read<TideStateStore>().writeFreeEnabled(value);
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                FilledButton.tonalIcon(
                  onPressed:
                      _assistantId != null &&
                          _freeEnabled &&
                          !_loading &&
                          !_runningNow
                      ? _runNow
                      : null,
                  icon: _runningNow
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.play_arrow),
                  label: Text(_runningNow ? '自由时间运行中…' : '立即运行自由时间'),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '手动测试不计每日 3 次额度；MCP 由自排定时任务执行。',
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.onSurface.withValues(alpha: 0.55),
                    ),
                  ),
                ),
              ],
            ),
          ),
          _freeDebugPanel(context),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 32),
              child: Center(child: CircularProgressIndicator()),
            )
          else ...[
            _sectionTitle(context, '口袋（下次自由时间带着）'),
            if (_pocket.isEmpty)
              _empty(context, '口袋是空的。')
            else
              for (final t in _pocket) _thoughtCard(context, t, pocket: true),
            const SizedBox(height: 16),
            _sectionTitle(context, 'open 念头（${_open.length}）'),
            if (_open.isEmpty)
              _empty(context, '现在没有 open 念头。')
            else
              for (final t in _open) _thoughtCard(context, t),
            const SizedBox(height: 16),
            _sectionTitle(context, '已处理（${_archive.length}）'),
            if (_archive.isEmpty)
              _empty(context, '还没有处理过的念头。')
            else
              for (final t in _archive) _archiveCard(context, t),
            const SizedBox(height: 16),
            _sectionTitle(context, '经历记忆（${_selfMemories.length}）'),
            if (_selfMemories.isEmpty)
              _empty(context, '还没有自由时间留下的经历。')
            else
              for (final m in _selfMemories) _selfMemoryCard(context, m),
          ],
        ],
      ),
    );
  }

  Widget _freeDebugPanel(BuildContext context) {
    if (_lastRun.isEmpty && _taskDigest.isEmpty) {
      return const SizedBox.shrink();
    }
    final cs = Theme.of(context).colorScheme;
    final tools = _lastRun['tools'];
    final atRaw = _lastRun['at']?.toString() ?? '';
    final at = DateTime.tryParse(atRaw);
    String fmt(DateTime d) {
      String two(int v) => v.toString().padLeft(2, '0');
      return '${d.year}-${two(d.month)}-${two(d.day)} '
          '${two(d.hour)}:${two(d.minute)}';
    }

    final atLabel = at == null ? atRaw : fmt(at.toLocal());
    final toolLabel = tools is List
        ? tools.map((e) => e.toString()).join('、')
        : '';
    final error = _lastRun['error']?.toString() ?? '';
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '最近一次自由时间',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurface,
                ),
              ),
              const SizedBox(height: 6),
              if (_lastRun.isNotEmpty) ...[
                Text(
                  '${atLabel.isEmpty ? '' : '时间：$atLabel · '}'
                  '工具 ${_lastRun['toolCalls'] ?? 0} 次 · '
                  '记忆 ${_lastRun['memories'] ?? 0} · '
                  '念头 ${_lastRun['thoughts'] ?? 0}（合并 ${_lastRun['thoughtsMerged'] ?? 0}，'
                  '跳过 ${_lastRun['thoughtsSkipped'] ?? 0}） · '
                  '回顾 ${_lastRun['reviewed'] ?? 0} · '
                  '主动消息 ${(_lastRun['sentProactive'] == true) ? 1 : 0} · '
                  '自排任务 ${_lastRun['scheduledTasks'] ?? 0}',
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.45,
                    color: cs.onSurface.withValues(alpha: 0.75),
                  ),
                ),
                if (toolLabel.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      '工具：$toolLabel',
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.4,
                        color: cs.onSurface.withValues(alpha: 0.6),
                      ),
                    ),
                  ),
                if (error.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      '错误：$error',
                      style: TextStyle(fontSize: 12, color: cs.error),
                    ),
                  ),
              ],
              if (_taskDigest.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  '最近自排任务结果',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface.withValues(alpha: 0.75),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  _taskDigest,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.45,
                    color: cs.onSurface.withValues(alpha: 0.65),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _sectionTitle(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.only(top: 8, bottom: 8),
    child: Text(
      text,
      style: Theme.of(
        context,
      ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
    ),
  );

  Widget _empty(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 13,
        color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
      ),
    ),
  );

  Widget _thoughtCard(
    BuildContext context,
    ThoughtEntry thought, {
    bool pocket = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      elevation: 0,
      color: cs.surfaceContainerHighest.withValues(alpha: 0.4),
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(thought.content, style: const TextStyle(fontSize: 14)),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Text(
                    [
                      _sourceLabel(thought.source),
                      _date(thought.createdAt),
                      if (thought.affectKnown)
                        'V ${thought.valence.toStringAsFixed(1)} · A ${thought.arousal.toStringAsFixed(1)}',
                    ].join(' · '),
                    style: TextStyle(
                      fontSize: 11,
                      color: cs.onSurface.withValues(alpha: 0.55),
                    ),
                  ),
                ),
                if (!pocket) ...[
                  _miniAction(
                    context,
                    '想通',
                    () => _review(thought, ThoughtStatus.resolved),
                  ),
                  _miniAction(
                    context,
                    '搁着',
                    () => _review(thought, ThoughtStatus.shelved),
                  ),
                  _miniAction(
                    context,
                    '不想了',
                    () => _review(thought, ThoughtStatus.dropped),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _archiveCard(BuildContext context, ThoughtEntry thought) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      elevation: 0,
      color: cs.surfaceContainerHighest.withValues(alpha: 0.25),
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(thought.content, style: const TextStyle(fontSize: 14)),
            if (thought.resolution != null && thought.resolution!.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '想通：${thought.resolution}',
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.primary.withValues(alpha: 0.85),
                  ),
                ),
              ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Text(
                    [
                      _statusLabel(thought.status),
                      _sourceLabel(thought.source),
                      _date(thought.updatedAt),
                      if (thought.archiveReason != null) thought.archiveReason!,
                      if (thought.shelvedUntil != null)
                        '到 ${_date(thought.shelvedUntil!)}',
                    ].join(' · '),
                    style: TextStyle(
                      fontSize: 11,
                      color: cs.onSurface.withValues(alpha: 0.55),
                    ),
                  ),
                ),
                _miniAction(context, '恢复', () => _restore(thought)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _selfMemoryCard(BuildContext context, MemoryEntry memory) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      elevation: 0,
      color: cs.surfaceContainerHighest.withValues(alpha: 0.25),
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(memory.content, style: const TextStyle(fontSize: 14)),
            const SizedBox(height: 4),
            Text(
              [
                _sourceLabel(memory.source.name),
                _date(memory.updatedAt),
                if (memory.affectKnown)
                  'V ${memory.valence.toStringAsFixed(1)} · A ${memory.arousal.toStringAsFixed(1)}',
                'strength ${memory.strength.toStringAsFixed(2)}',
              ].join(' · '),
              style: TextStyle(
                fontSize: 11,
                color: cs.onSurface.withValues(alpha: 0.55),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _miniAction(BuildContext context, String label, VoidCallback onTap) =>
      TextButton(
        style: TextButton.styleFrom(
          minimumSize: const Size(0, 32),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        onPressed: onTap,
        child: Text(label, style: const TextStyle(fontSize: 12)),
      );

  static String _sourceLabel(String source) {
    switch (source) {
      case 'chat':
        return '聊天';
      case 'offline':
        return '自由时间';
      case 'manual':
        return '手动';
      case 'nightly':
        return '夜间';
      default:
        return source.isEmpty ? '未知' : source;
    }
  }

  static String _statusLabel(ThoughtStatus status) {
    switch (status) {
      case ThoughtStatus.open:
        return 'open';
      case ThoughtStatus.resolved:
        return '想通';
      case ThoughtStatus.shelved:
        return '搁着';
      case ThoughtStatus.dropped:
        return '不想了';
    }
  }

  static String _date(DateTime at) {
    final local = at.isUtc ? at.toLocal() : at;
    return '${local.year.toString().padLeft(4, '0')}-'
        '${local.month.toString().padLeft(2, '0')}-'
        '${local.day.toString().padLeft(2, '0')}';
  }
}
