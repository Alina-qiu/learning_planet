import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';
import '../../auth_family/application/parent_child_access.dart';
import '../data/cleanup_repository.dart';
import '../data/review_repository.dart';
import '../data/question_catalog.dart';
import '../../tasks/application/task_providers.dart';
import '../data/question_media_repository.dart';
import '../../worksheets/data/worksheet_repository.dart';

class CleanupScreen extends ConsumerStatefulWidget {
  const CleanupScreen({
    required this.childId,
    required this.familyId,
    this.questionIds = const [],
    super.key,
  });
  final String childId, familyId;
  final List<String> questionIds;
  @override
  ConsumerState<CleanupScreen> createState() => _CleanupScreenState();
}

class _CleanupScreenState extends ConsumerState<CleanupScreen> {
  bool _busy = false, _closed = false;
  int _generation = 0;
  Route<bool>? _dialog;
  ({String scope, List<String> ids, String key, String digest})? _uncertain;
  late ParentChildAccess? _opened;
  ({String family, String child}) get _target =>
      (family: widget.familyId, child: widget.childId);
  bool get _authorized => hasParentChildAccess(ref, _target, _opened);
  CleanupHistoryScope get _history =>
      (family: widget.familyId, child: widget.childId, access: _opened!);

  void _check(int generation) {
    if (!mounted || generation != _generation || !_authorized) {
      throw StateError('家长授权或清理范围已变化，请返回错题本重新验证');
    }
  }

  @override
  void initState() {
    super.initState();
    _opened = ref.read(parentChildAccessProvider(_target));
  }

  void _invalidateAccess() {
    _generation++;
    _busy = false;
    _opened = null;
    _uncertain = null;
    final dialog = _dialog;
    _dialog = null;
    if (dialog != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (dialog.isActive) dialog.navigator?.removeRoute(dialog);
      });
    }
  }

  @override
  void didUpdateWidget(CleanupScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.childId != oldWidget.childId ||
        widget.familyId != oldWidget.familyId ||
        !listEquals(widget.questionIds, oldWidget.questionIds)) {
      _invalidateAccess();
      _closed = false;
      _opened = ref.read(parentChildAccessProvider(_target));
    }
  }

  @override
  void dispose() {
    _invalidateAccess();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy || !_authorized) return;
    final generation = _generation;
    final child = widget.childId, history = _history;
    setState(() => _busy = true);
    try {
      _check(generation);
      await action();
    } catch (error) {
      if (mounted && _generation == generation && _authorized) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              error is CleanupPreviewChanged
                  ? error.toString()
                  : '未能确认清理结果，请联网后核对清理记录并重试原任务。',
            ),
          ),
        );
      }
    } finally {
      if (mounted && _generation == generation) {
        ref.invalidate(cleanupJobsProvider(history));
        ref.invalidate(reviewQuestionsProvider(child));
        ref.invalidate(questionCatalogRepositoryProvider);
        ref.invalidate(reviewOverviewProvider(child));
        ref.invalidate(reviewTaskProvider);
        ref.invalidate(questionProvenanceProvider);
        ref.invalidate(questionImageUrlProvider);
        ref.invalidate(worksheetHistoryProvider(child));
        ref.invalidate(worksheetBytesProvider);
        ref.invalidate(tasksProvider(child));
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _request(String scope) => _run(() async {
    final repo = ref.read(cleanupRepositoryProvider);
    final ids = scope == 'abandoned_ocr'
        ? <String>[]
        : List.of(widget.questionIds);
    final generation = _generation;
    final preview = await repo.preview(widget.childId, scope, ids);
    if (!mounted || generation != _generation || !_authorized) return;
    final digest = preview['preview_digest'];
    if (digest is! String || !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('当前服务尚不能核对清理范围，请更新服务后重试。')));
      return;
    }
    var phrase = '';
    final dialog = DialogRoute<bool>(
      context: context,
      themes: InheritedTheme.capture(
        from: context,
        to: Navigator.of(context, rootNavigator: true).context,
      ),
      builder: (context) => AlertDialog(
        title: const Text('永久删除，无法恢复'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '涉及 ${preview['questions']} 道题、${preview['drafts']} 个图片记录、${preview['files']} 个文件、${preview['worksheets']} 份关联 PDF、${preview['exports']} 份关联导出、${preview['ai_requests']} 条 AI 记录。将处理 ${preview['review_items']} 条逐题复习记录、${preview['unfinished_reviews']} 个未完成复习。正在生成的 PDF 需等待旧进程结束后清理。',
              ),
              Text(
                scope == 'originals'
                    ? '只删除原图，保留处理图、错题及复习。'
                    : scope == 'abandoned_ocr'
                    ? '清理本人超过24小时且尚未入库的图片草稿，包括已提交但待家长确认的错题。'
                    : '删除题目与图片，历史题目和答案脱敏；受影响复习任务的本机待同步答案也会清除。已结算金币及XP不撤回。',
              ),
              if ((preview['linked_questions'] as int? ?? 0) > 0)
                Text('保留 ${preview['linked_questions']} 道相似题，解除与原题的来源关联。'),
              TextField(
                onChanged: (value) => phrase = value,
                decoration: const InputDecoration(labelText: '输入“永久删除”确认'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              if (phrase == '永久删除') {
                Navigator.pop(context, true);
              }
            },
            child: const Text('确认永久删除'),
          ),
        ],
      ),
    );
    _dialog = dialog;
    final confirmed = await Navigator.of(
      context,
      rootNavigator: true,
    ).push(dialog);
    if (!mounted ||
        generation != _generation ||
        !_authorized ||
        confirmed != true) {
      return;
    }
    _uncertain = (
      scope: scope,
      ids: ids,
      key: const Uuid().v4(),
      digest: digest,
    );
    await _submit();
  });
  Future<void> _submit() async {
    final intent = _uncertain!;
    try {
      final generation = _generation;
      await ref
          .read(cleanupRepositoryProvider)
          .request(
            widget.childId,
            intent.scope,
            intent.ids,
            intent.key,
            intent.digest,
            checkAccess: () => _check(generation),
          );
      if (mounted && _uncertain == intent && _authorized) _uncertain = null;
    } on CleanupPreviewChanged {
      if (mounted && _uncertain == intent) _uncertain = null;
      rethrow;
    }
  }

  @override
  Widget build(BuildContext context) {
    final generation = _generation;
    ref.listen(parentChildAccessProvider(_target), (_, access) {
      if (!_closed && access != _opened) {
        setState(() {
          _closed = _opened != null;
          _invalidateAccess();
          if (!_closed) _opened = access;
        });
      }
    });
    if (_closed) {
      return Scaffold(
        appBar: AppBar(title: const Text('永久清理')),
        body: const Center(child: Text('孩子、账号或家长授权已变化。请返回错题本重新打开。')),
      );
    }
    final authorized =
        _opened != null &&
        ref.watch(parentChildAccessProvider(_target)) == _opened;
    return Scaffold(
      appBar: AppBar(
        title: const Text('永久清理'),
        actions: [
          IconButton(
            onPressed: !authorized || _busy
                ? null
                : () => ref.invalidate(cleanupJobsProvider(_history)),
            icon: const Icon(Icons.refresh, semanticLabel: '刷新清理记录'),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('归档可以恢复，永久清理无法恢复。清理任务保存到服务端；失败或网络中断不代表已删除，请查看记录并重试。'),
          if (!authorized) const Text('请返回错题本，验证家长 PIN 后重新打开。'),
          if (_busy) const Text('正在确认真实文件清理状态…'),
          if (_uncertain != null && !_busy)
            FilledButton(
              onPressed: () => _run(_submit),
              child: const Text('查询或重试上次清理'),
            ),
          if (widget.questionIds.isNotEmpty) ...[
            FilledButton(
              onPressed: authorized && !_busy && _uncertain == null
                  ? () => _request('questions')
                  : null,
              child: Text('永久删除所选 ${widget.questionIds.length} 道题'),
            ),
            OutlinedButton(
              onPressed: authorized && !_busy && _uncertain == null
                  ? () => _request('originals')
                  : null,
              child: const Text('仅清理所选题目的原图'),
            ),
          ],
          OutlinedButton(
            onPressed: authorized && !_busy && _uncertain == null
                ? () => _request('abandoned_ocr')
                : null,
            child: const Text('清理本人超过24小时的未保存图片'),
          ),
          const Divider(),
          const Text('服务端清理记录'),
          if (authorized)
            ref
                .watch(cleanupJobsProvider(_history))
                .when(
                  loading: () => const Text('读取清理记录…'),
                  error: (_, _) => const Text('暂时无法读取清理记录，请联网后刷新。'),
                  data: (jobs) => Column(
                    children: [
                      for (final job in jobs)
                        ListTile(
                          title: Text(
                            '${_scopeLabel(job['scope'])} · ${_statusLabel(job['status'])}',
                          ),
                          subtitle: Text(
                            '尝试 ${job['attempts']} 次 · ${job['created_at']}${job['error_code'] == null ? '' : '\n${_failureLabel(job['error_code'])}'}',
                          ),
                          leading: job['status'] == 'completed'
                              ? const Icon(Icons.check_circle_outline)
                              : null,
                          trailing: TextButton(
                            onPressed: _busy
                                ? null
                                : () => _run(
                                    () => ref
                                        .read(cleanupRepositoryProvider)
                                        .retry(
                                          job['id'] as String,
                                          checkAccess: () => _check(generation),
                                        ),
                                  ),
                            child: Text(
                              job['status'] == 'completed'
                                  ? '核对本机记录'
                                  : '重试 / 查询',
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
        ],
      ),
    );
  }
}

String _scopeLabel(Object? scope) => switch (scope) {
  'questions' => '所选错题及关联记录',
  'originals' => '所选错题原图',
  'abandoned_ocr' => '未保存图片草稿',
  'worksheets' => '练习卷',
  'child' => '孩子数据',
  _ => '清理任务',
};

String _statusLabel(Object? status) => switch (status) {
  'queued' => '排队中',
  'running' => '执行中',
  'failed' => '清理失败',
  'completed' => '清理完成',
  _ => '状态待核对',
};

String _failureLabel(Object? code) => switch (code) {
  'STORAGE_REMOVE_FAILED' => '文件删除未完成，请重试原任务。',
  'STORAGE_VERIFY_FAILED' => '文件删除结果未能核实，请重试原任务。',
  'INVALID_MANIFEST' => '文件清单未能核实，请重试原任务。',
  _ => '清理结果尚未确认，请重试原任务。',
};
