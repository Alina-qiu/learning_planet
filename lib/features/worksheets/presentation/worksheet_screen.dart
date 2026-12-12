import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';
import '../../auth_family/application/parent_child_access.dart';
import '../../wrong_questions/data/question_catalog.dart';
import '../../wrong_questions/presentation/question_presentation.dart'
    show questionMasteryLabels, questionSubjectLabel;
import '../data/worksheet_question_titles.dart';
import '../data/worksheet_repository.dart';
import 'worksheet_pdf_screen.dart';

class WorksheetScreen extends StatelessWidget {
  const WorksheetScreen({
    required this.childId,
    required this.familyId,
    this.initialQuestionIds = const [],
    this.initialScope,
    super.key,
  });
  final String childId, familyId;
  final List<String> initialQuestionIds;
  final QuestionCatalogScope? initialScope;
  @override
  Widget build(BuildContext context) => _WorksheetBuilder(
    key: ValueKey((childId, familyId)),
    childId: childId,
    familyId: familyId,
    initialQuestionIds: initialQuestionIds,
    initialScope: initialScope,
  );
}

class _WorksheetBuilder extends ConsumerStatefulWidget {
  const _WorksheetBuilder({
    required this.childId,
    required this.familyId,
    required this.initialQuestionIds,
    required this.initialScope,
    super.key,
  });
  final String childId, familyId;
  final List<String> initialQuestionIds;
  final QuestionCatalogScope? initialScope;
  @override
  ConsumerState<_WorksheetBuilder> createState() => _WorksheetScreenState();
}

class _WorksheetScreenState extends ConsumerState<_WorksheetBuilder> {
  final _title = TextEditingController(text: '学习星球练习卷');
  late final TextEditingController _search;
  Timer? _searchDebounce;
  final _deleteKeys = <String, String>{};
  final _pickedTitles = <String, String>{};
  late final List<String> _selected;
  late final List<String> _initialIds;
  late final ParentChildAccess? _openedAccess;
  ModalRoute<dynamic>? _route;
  bool _closed = false;
  ({String family, String child}) get _target =>
      (family: widget.familyId, child: widget.childId);
  bool get _allowed =>
      mounted && !_closed && hasParentChildAccess(ref, _target, _openedAccess);
  bool get _canAct => _allowed && _route?.isCurrent == true;
  late String _kind, _subject, _mastery, _archive;
  String _key = const Uuid().v4(),
      _orientation = 'portrait',
      _pinyinMode = 'word_to_pinyin',
      _grid = 'both',
      _keyword = '';
  int _margin = 12, _blankLines = 3, _repeats = 1;
  bool _questions = true,
      _answers = false,
      _explanations = false,
      _busy = false,
      _pending = false,
      _activeJobs = false;
  Map<String, dynamic>? _frozenConfig;
  List<String>? _frozenIds;
  late final Timer _timer;
  @override
  void initState() {
    super.initState();
    _openedAccess = ref.read(parentChildAccessProvider(_target));
    _initialIds = List.unmodifiable(
      widget.initialQuestionIds.toSet().take(100),
    );
    _selected = List.of(_initialIds);
    final scope = widget.initialScope;
    final initial =
        scope?.child == widget.childId && scope?.family == widget.familyId
        ? scope
        : null;
    _kind = initial?.kind ?? 'all';
    _subject = initial?.subject ?? 'all';
    _mastery = initial?.mastery ?? 'all';
    _archive = initial?.archive ?? 'all';
    _keyword = initial?.keyword ?? '';
    _search = TextEditingController(text: _keyword);
    _timer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (_activeJobs) _refreshHistory();
    });
  }

  void _refreshHistory() {
    if (!_allowed) return;
    final history = worksheetHistoryProvider(widget.childId);
    if (!ref.read(history).isLoading) ref.invalidate(history);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  @override
  void dispose() {
    _timer.cancel();
    _searchDebounce?.cancel();
    _search.dispose();
    _title.dispose();
    super.dispose();
  }

  Future<void> _run(
    Future<void> Function() action, {
    String? failureMessage,
  }) async {
    if (_busy || !_canAct) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (error) {
      if (mounted && _canAct) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              failureMessage ?? '尚未确认完成：$error。请在历史记录重试同一份组卷，不会重复建卷或扣费。',
            ),
          ),
        );
      }
    } finally {
      if (_allowed) {
        ref.invalidate(worksheetHistoryProvider(widget.childId));
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _delete(String id, {required bool recovering}) async {
    if (_busy || !_canAct) return;
    if (!recovering) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: const Text('永久删除 PDF？'),
          content: const Text(
            '将清除服务端 PDF 和题目、答案快照，无法恢复。已下载或分享的外部副本无法远程删除。正在生成的文件需等待旧进程结束后清理。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认永久删除'),
            ),
          ],
        ),
      );
      if (!_canAct || confirmed != true) return;
    }
    await _run(() async {
      final result = await ref
          .read(worksheetRepositoryProvider)
          .cleanup(
            widget.childId,
            id,
            requestId: recovering
                ? null
                : _deleteKeys.putIfAbsent(id, () => const Uuid().v4()),
            checkAccess: () {
              if (!_canAct) throw StateError('家长授权已变化');
            },
          );
      final access = _openedAccess;
      if (mounted && _canAct && access != null) {
        ref.invalidate(
          worksheetBytesProvider((
            job: id,
            child: widget.childId,
            access: access,
          )),
        );
        final message = switch (result) {
          WorksheetCleanupResult.queued => '清理任务已排队，生成历史会继续更新。',
          WorksheetCleanupResult.running => '正在清理这份练习卷，生成历史会继续更新。',
          WorksheetCleanupResult.completed => '这份练习卷已清理完成。',
          WorksheetCleanupResult.otherParent =>
            '这份练习卷已有其他家长的清理记录。可在此查看进度，由发起家长重试。',
          WorksheetCleanupResult.relatedCleanup =>
            '这份练习卷已纳入关联清理，请到错题本的清理记录查看原任务。',
        };
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      }
    }, failureMessage: '暂时无法确认清理进度。请刷新生成历史，再查询这份练习卷。');
  }

  Future<void> _create() => _run(() async {
    if (!_pending) {
      if (_selected.isEmpty ||
          _title.text.trim().isEmpty ||
          !_questions && !_answers && !_explanations) {
        throw StateError('请选择题目、填写标题，并至少打开题目/答案/解析中的一项');
      }
      _frozenIds = List.of(_selected);
      _frozenConfig = {
        'title': _title.text.trim(),
        'orientation': _orientation,
        'margin_mm': _margin,
        'blank_lines': _blankLines,
        'repeats': _repeats,
        'pinyin_mode': _pinyinMode,
        'grid': _grid,
        'include_questions': _questions,
        'include_answers': _answers,
        'include_explanations': _explanations,
      };
      setState(() => _pending = true);
    }
    await ref
        .read(worksheetRepositoryProvider)
        .create(widget.childId, _frozenIds!, _frozenConfig!, _key);
    if (mounted && _canAct) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('服务端已受理，请在生成历史查看进度；不扣金币或XP。')),
      );
    }
  });
  Future<void> _new() async {
    if (!_canAct) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('新建另一份组卷？'),
        content: const Text('当前卷可能已创建，请先检查历史记录。新建会使用新的标识，原记录仍保留30天。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认新建'),
          ),
        ],
      ),
    );
    if (confirmed == true && _canAct) {
      setState(() {
        _key = const Uuid().v4();
        _pending = false;
        _frozenIds = null;
        _frozenConfig = null;
      });
    }
  }

  Widget _choice(
    String label,
    String value,
    Map<String, String> values,
    void Function(String) change,
    bool editable,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('$label：'),
      Semantics(
        label: label,
        child: DropdownButton<String>(
          value: value,
          isExpanded: true,
          itemHeight: null,
          items: [
            for (final entry in values.entries)
              DropdownMenuItem(value: entry.key, child: Text(entry.value)),
          ],
          onChanged: editable
              ? (value) => setState(() => change(value!))
              : null,
        ),
      ),
    ],
  );
  void _changeSearch(String value) {
    _searchDebounce?.cancel();
    setState(() {});
    if (value.trim() == _keyword) return;
    _searchDebounce = Timer(const Duration(milliseconds: 300), () {
      if (_allowed) setState(() => _keyword = value.trim());
    });
  }

  QuestionCatalogScope _catalogScope(String kind) => questionCatalogScope(
    child: widget.childId,
    family: widget.familyId,
    kind: kind,
    subject: _subject,
    mastery: _mastery,
    archive: _archive,
    keyword: _keyword,
  );

  void _selectRows(Iterable<Map<String, dynamic>> rows) {
    if (!_canAct || _pending || _busy) return;
    setState(() {
      for (final row in rows) {
        if (_selected.length >= 100) break;
        final id = row['id'] as String;
        if (_selected.contains(id)) continue;
        _selected.add(id);
        _pickedTitles[id] = row['final_text'] as String;
      }
    });
  }

  Widget _filter(
    String label,
    String selected,
    Map<String, String> choices,
    ValueChanged<String> change,
    bool editable,
  ) => Semantics(
    label: label,
    child: DropdownButton<String>(
      key: ValueKey('worksheet-filter-$label'),
      value: selected,
      itemHeight: null,
      items: [
        for (final choice in choices.entries)
          DropdownMenuItem(value: choice.key, child: Text(choice.value)),
      ],
      onChanged: editable ? (next) => setState(() => change(next!)) : null,
    ),
  );

  List<Widget> _catalogSlivers(
    QuestionCatalogScope scope,
    AsyncValue<QuestionCatalogPage> result,
    bool editable,
  ) {
    final category = scope.kind == 'pinyin' ? '拼音词语' : '错题';
    final controller = questionCatalogProvider(scope);
    return result.when(
      loading: () => [SliverToBoxAdapter(child: Text('正在读取$category…'))],
      error: (_, _) => [
        SliverToBoxAdapter(
          child: TextButton(
            onPressed: () => ref.read(controller.notifier).load(),
            child: Text('$category读取失败，重新读取'),
          ),
        ),
      ],
      data: (page) => [
        SliverToBoxAdapter(
          child: Text(
            '$category · 已加载 ${page.items.length} 条${page.offline ? '（离线缓存）' : ''}',
          ),
        ),
        if (page.items.isEmpty)
          SliverToBoxAdapter(child: Text('没有符合这些条件的$category')),
        SliverList.builder(
          itemCount: page.items.length,
          itemBuilder: (context, index) {
            final row = page.items[index], id = row['id'] as String;
            final picked = _selected.contains(id);
            return CheckboxListTile(
              key: ValueKey('worksheet-pick-$id'),
              value: picked,
              onChanged: editable && (picked || _selected.length < 100)
                  ? (value) {
                      if (!_allowed) return;
                      if (value == true) {
                        _selectRows([row]);
                      } else {
                        setState(() {
                          _selected.remove(id);
                          _pickedTitles.remove(id);
                        });
                      }
                    }
                  : null,
              title: Text(
                row['final_text'] as String,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                scope.kind == 'pinyin'
                    ? '拼音词语'
                    : '错题 · ${questionSubjectLabel(row['subject'])}',
              ),
            );
          },
        ),
        if (page.next != null)
          SliverToBoxAdapter(
            child: OutlinedButton(
              key: ValueKey('worksheet-more-${scope.kind}'),
              onPressed: page.loadingMore
                  ? null
                  : () => ref.read(controller.notifier).load(more: true),
              child: Text(
                page.loadingMore
                    ? '正在加载…'
                    : page.error == null
                    ? '继续查看$category'
                    : '重试加载更多$category',
              ),
            ),
          ),
      ],
    );
  }

  Widget _builder(bool editable) {
    final searching = _search.text.trim() != _keyword;
    final scopes = [
      for (final kind in ['question', 'pinyin'])
        if (_kind == 'all' || _kind == kind) _catalogScope(kind),
    ];
    final pages = {
      if (!searching)
        for (final scope in scopes)
          scope: ref.watch(questionCatalogProvider(scope)),
    };
    final loaded = pages.values.expand(
      (page) => page.valueOrNull?.items ?? const <Map<String, dynamic>>[],
    );
    final hasUnselected = loaded.any((row) => !_selected.contains(row['id']));
    final scopeLabel = [
      if (_kind != 'all') _kind == 'pinyin' ? '拼音词库' : '错题',
      if (_subject != 'all') questionSubjectLabel(_subject),
      if (_mastery != 'all') questionMasteryLabels[_mastery],
      if (_archive != 'all') _archive == 'active' ? '未归档' : '已归档',
      if (_keyword.isNotEmpty) '关键词“$_keyword”',
    ].whereType<String>().join(' · ');
    final titlesProvider = worksheetQuestionTitlesProvider((
      family: widget.familyId,
      child: widget.childId,
      ids: _initialIds,
    ));
    final initialTitles = _initialIds.isEmpty
        ? const AsyncData(<String, String>{})
        : ref.watch(titlesProvider);

    final picker = CustomScrollView(
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          sliver: SliverList.list(
            children: [
              const Text('选择错题和拼音词语，拖动已选列表调整顺序。服务器冻结题干与答案，之后编辑源题不改变已创建的卷。'),
              if (scopeLabel.isNotEmpty) Text('当前筛选：$scopeLabel'),
              if (_selected.length >= 100)
                const Text('已选满 100 题。如需添加其他题目，请先移除部分已选题。'),
              TextField(
                controller: _title,
                enabled: editable,
                maxLength: 60,
                decoration: const InputDecoration(labelText: '试卷标题'),
              ),
              _choice(
                'A4方向',
                _orientation,
                {'portrait': '纵向', 'landscape': '横向'},
                (value) => _orientation = value,
                editable,
              ),
              Text('边距 $_margin mm（至少12 mm）'),
              Slider(
                value: _margin.toDouble(),
                min: 12,
                max: 25,
                divisions: 13,
                onChanged: editable
                    ? (value) => setState(() => _margin = value.round())
                    : null,
              ),
              Text('普通题作答空行 $_blankLines'),
              Slider(
                value: _blankLines.toDouble(),
                min: 0,
                max: 12,
                divisions: 12,
                onChanged: editable
                    ? (value) => setState(() => _blankLines = value.round())
                    : null,
              ),
              Text('作答区重复 $_repeats 次'),
              Slider(
                value: _repeats.toDouble(),
                min: 1,
                max: 5,
                divisions: 4,
                onChanged: editable
                    ? (value) => setState(() => _repeats = value.round())
                    : null,
              ),
              _choice(
                '拼音模式',
                _pinyinMode,
                {
                  'word_to_pinyin': '看词写拼音',
                  'pinyin_to_word': '看拼音写词',
                  'mixed': '固定随机混合',
                },
                (value) => _pinyinMode = value,
                editable,
              ),
              _choice(
                '拼音作答区',
                _grid,
                {
                  'both': '四线格 + 田字格',
                  'four_lines': '四线三格',
                  'tianzige': '田字格',
                  'none': '普通空行',
                },
                (value) => _grid = value,
                editable,
              ),
              CheckboxListTile(
                value: _questions,
                onChanged: editable
                    ? (value) => setState(() => _questions = value!)
                    : null,
                title: const Text('包含题目页'),
              ),
              CheckboxListTile(
                value: _answers,
                onChanged: editable
                    ? (value) => setState(() => _answers = value!)
                    : null,
                title: const Text('包含独立答案页'),
              ),
              CheckboxListTile(
                value: _explanations,
                onChanged: editable
                    ? (value) => setState(() => _explanations = value!)
                    : null,
                title: const Text('包含解析（独立于答案开关）'),
              ),
              const Divider(),
              Text('已选 ${_selected.length}/100 · 可拖动排序'),
              ReorderableListView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: _selected.length,
                // Preserve Flutter 3.38 support; onReorderItem requires 3.41.
                // ignore: deprecated_member_use
                onReorder: (oldIndex, newIndex) {
                  if (!editable || !_allowed) return;
                  setState(() {
                    if (newIndex > oldIndex) newIndex--;
                    final id = _selected.removeAt(oldIndex);
                    _selected.insert(newIndex, id);
                  });
                },
                itemBuilder: (context, index) {
                  final id = _selected[index];
                  final title =
                      _pickedTitles[id] ??
                      initialTitles.valueOrNull?[id] ??
                      (initialTitles.isLoading ? '正在读取题目名称…' : '源题暂时无法读取');
                  return ListTile(
                    key: ValueKey(id),
                    title: Text(
                      '${index + 1}. $title',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    leading: IconButton(
                      tooltip: '移除第${index + 1}题',
                      onPressed: editable
                          ? () => setState(() {
                              _selected.remove(id);
                              _pickedTitles.remove(id);
                            })
                          : null,
                      icon: const Icon(Icons.remove_circle_outline),
                    ),
                  );
                },
              ),
              if (initialTitles.hasError)
                TextButton(
                  onPressed: () => ref.invalidate(titlesProvider),
                  child: const Text('重试读取已选题目名称'),
                ),
              TextField(
                key: const ValueKey('worksheet-search'),
                controller: _search,
                enabled: editable,
                maxLength: 100,
                decoration: const InputDecoration(labelText: '搜索可选题目或知识点'),
                onChanged: _changeSearch,
              ),
              Wrap(
                spacing: 16,
                children: [
                  _filter(
                    '题目类型',
                    _kind,
                    {'all': '全部类型', 'question': '错题', 'pinyin': '拼音词库'},
                    (value) => _kind = value,
                    editable,
                  ),
                  _filter(
                    '学科',
                    _subject,
                    {
                      'all': '全部学科',
                      'math': '数学',
                      'chinese': '语文',
                      'english': '英语',
                    },
                    (value) => _subject = value,
                    editable,
                  ),
                  _filter(
                    '掌握状态',
                    _mastery,
                    {'all': '全部状态', ...questionMasteryLabels},
                    (value) => _mastery = value,
                    editable,
                  ),
                  _filter(
                    '归档状态',
                    _archive,
                    {'all': '全部记录', 'active': '未归档', 'archived': '已归档'},
                    (value) => _archive = value,
                    editable,
                  ),
                ],
              ),
              if (searching) const Text('正在查找…'),
            ],
          ),
        ),
        for (final entry in pages.entries)
          ..._catalogSlivers(entry.key, entry.value, editable).map(
            (sliver) => SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              sliver: sliver,
            ),
          ),
        const SliverToBoxAdapter(child: SizedBox(height: 16)),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (editable)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: OutlinedButton(
              key: const ValueKey('worksheet-select-loaded'),
              onPressed: hasUnselected && _selected.length < 100
                  ? () => _selectRows(loaded)
                  : null,
              child: const Text('选中已加载的筛选结果'),
            ),
          ),
        Expanded(child: picker),
      ],
    );
  }

  Widget _historyJob(Map<String, dynamic> job) {
    final id = job['id'] as String;
    final status = job['status'];
    final expired = job['is_expired'];
    final available = expired == false;
    final label = switch (status) {
      'deleting' => '正在删除',
      'deleted' => '已删除',
      _ when expired == true => '已到期',
      _ when !available => '保留状态待确认',
      'queued' => '等待生成',
      'running' => '正在生成',
      'ready' => '可预览',
      'failed' => '生成失败',
      _ => '状态待确认',
    };
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              (job['config'] as Map)['title'] as String? ?? '已永久删除的组卷',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text('$label · ${job['progress']}% · ${job['pages'] ?? '-'}页'),
            if (status != 'deleted')
              Text(
                '保留至 ${DateFormat('yyyy-MM-dd HH:mm').format(DateTime.parse(job['expires_at'] as String).toLocal())}（本机时间）',
              ),
            if (status == 'failed' && available) const Text('生成未完成，可重试同一份组卷。'),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                if (status == 'ready' && available)
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => Navigator.of(context).push<void>(
                            MaterialPageRoute(
                              builder: (_) => WorksheetPdfScreen(
                                id: id,
                                childId: widget.childId,
                                familyId: widget.familyId,
                              ),
                            ),
                          ),
                    child: const Text('预览 / 导出'),
                  )
                else if (['queued', 'running', 'failed'].contains(status) &&
                    available)
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => _run(
                            () => ref
                                .read(worksheetRepositoryProvider)
                                .generate(id),
                          ),
                    child: const Text('重试 / 查询'),
                  ),
                if (status != 'deleted')
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => _delete(id, recovering: status == 'deleting'),
                    child: Text(
                      status == 'deleting' ? '查询 / 重试清理' : '永久删除 PDF',
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(parentChildAccessProvider(_target), (_, access) {
      if (!_closed && access != _openedAccess) {
        _searchDebounce?.cancel();
        setState(() {
          _closed = true;
          _selected.clear();
          _pickedTitles.clear();
          _frozenIds = null;
          _frozenConfig = null;
        });
      }
    });
    if (!_allowed) {
      return Scaffold(
        appBar: AppBar(title: const Text('A4组卷与PDF')),
        body: const Center(child: Text('请先返回首页验证家长PIN')),
      );
    }
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('A4组卷与PDF'),
          actions: [
            IconButton(
              tooltip: '刷新生成历史',
              onPressed: _busy ? null : _refreshHistory,
              icon: const Icon(Icons.refresh),
            ),
          ],
          bottom: const TabBar(
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            tabs: [
              Tab(text: '混合选题与配置'),
              Tab(text: '生成历史'),
            ],
          ),
        ),
        body: SafeArea(
          top: false,
          bottom: false,
          child: Column(
            children: [
              if (_busy) const Text('正在提交或核对生成状态…'),
              if (_pending) const Text('当前请求配置已冻结，重试不会重复建卷。'),
              Expanded(
                child: TabBarView(
                  children: [
                    _builder(!_busy && !_pending),
                    ref
                        .watch(worksheetHistoryProvider(widget.childId))
                        .when(
                          loading: () =>
                              const Center(child: CircularProgressIndicator()),
                          error: (error, _) =>
                              Center(child: Text('历史读取失败：$error')),
                          data: (jobs) {
                            _activeJobs = jobs.any(
                              (job) =>
                                  job['status'] == 'deleting' ||
                                  (job['is_expired'] == false &&
                                      [
                                        'queued',
                                        'running',
                                      ].contains(job['status'])),
                            );
                            return ListView(
                              padding: const EdgeInsets.all(16),
                              children: [
                                const Text(
                                  '服务端保留30天，生成失败可以重试相同记录，不额外收费。进度自动刷新；预览、下载和导出需有效家长PIN。',
                                ),
                                for (final job in jobs) _historyJob(job),
                              ],
                            );
                          },
                        ),
                  ],
                ),
              ),
            ],
          ),
        ),
        bottomNavigationBar: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final create = FilledButton(
                  onPressed: _busy ? null : _create,
                  child: Text(_pending ? '重试同一份组卷' : '生成服务端 PDF'),
                );
                final another = TextButton(
                  onPressed: _busy ? null : _new,
                  child: const Text('新建另一份'),
                );
                return constraints.maxWidth < 520
                    ? Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [create, if (_pending) another],
                      )
                    : Row(
                        children: [
                          Expanded(child: create),
                          if (_pending) another,
                        ],
                      );
              },
            ),
          ),
        ),
      ),
    );
  }
}
