import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';
import '../data/child_worksheet_access.dart';
import '../data/child_worksheet_repository.dart';
import 'worksheet_pdf_screen.dart';

class ChildWorksheetRequest {
  ChildWorksheetRequest(List<String> ids)
    : questionIds = List.unmodifiable(ids);
  final List<String> questionIds;
  final String key = const Uuid().v4();
  String? jobId;
}

class ChildWorksheetJobScreen extends ConsumerStatefulWidget {
  const ChildWorksheetJobScreen({
    required this.owner,
    required this.target,
    required this.request,
    super.key,
  });
  final String owner;
  final ({String family, String child}) target;
  final ChildWorksheetRequest request;

  @override
  ConsumerState<ChildWorksheetJobScreen> createState() =>
      _ChildWorksheetJobScreenState();
}

class _ChildWorksheetJobScreenState
    extends ConsumerState<ChildWorksheetJobScreen> {
  Timer? _poll;
  bool _closed = false, _reading = false, _rendering = false;
  String? _status, _error;
  int _progress = 0;

  bool get _allowed =>
      mounted &&
      !_closed &&
      ref.read(childWorksheetOwnerProvider(widget.target)) == widget.owner;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refresh(start: true));
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _render(ChildWorksheetRepository repository, String id) async {
    _rendering = true;
    try {
      await repository.generate(widget.target.child, id);
    } catch (_) {
      if (_allowed && _status != 'ready') {
        _poll?.cancel();
        setState(() => _error = '暂时无法确认生成结果，请核对同一份练习卷。');
      }
    } finally {
      _rendering = false;
    }
  }

  Future<void> _refresh({bool start = false, bool retry = false}) async {
    if (!_allowed || _reading) return;
    _poll?.cancel();
    setState(() {
      _reading = true;
      _error = null;
    });
    try {
      final repository = ref.read(childWorksheetRepositoryProvider);
      final request = widget.request, child = widget.target.child;
      var id = request.jobId;
      if (id == null) {
        id = await repository.create(child, request.questionIds, request.key);
        if (!_allowed) return;
        request.jobId = id;
      }
      final row = await repository.status(child, id);
      if (!_allowed) return;
      final status = row['status'] as String;
      if (!const {'ready', 'failed', 'queued', 'running'}.contains(status)) {
        throw StateError('练习卷状态未知');
      }
      final trigger =
          !_rendering &&
          (start || retry) &&
          (status == 'queued' || status == 'failed' && retry);
      setState(() {
        _status = trigger ? 'running' : status;
        _progress = row['progress'] as int? ?? 0;
      });
      if (trigger) unawaited(_render(repository, id));
      if (_status == 'running' || _status == 'queued') {
        _poll = Timer(const Duration(seconds: 2), () => _refresh());
      }
    } catch (_) {
      if (_allowed) setState(() => _error = '未能读取这份练习卷，请联网后再试。');
    } finally {
      if (mounted) setState(() => _reading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final access = childWorksheetOwnerProvider(widget.target);
    ref.listen(access, (_, owner) {
      if (owner != widget.owner) {
        _poll?.cancel();
        setState(() => _closed = true);
      }
    });
    final allowed = ref.watch(access) == widget.owner && !_closed;
    if (allowed && _status == 'ready') {
      return WorksheetPdfScreen.child(
        id: widget.request.jobId!,
        familyId: widget.target.family,
        childId: widget.target.child,
        owner: widget.owner,
      );
    }
    final failed = _error != null || _status == 'failed';
    return Scaffold(
      appBar: AppBar(title: const Text('无答案练习卷')),
      body: SafeArea(
        child: !allowed
            ? const Center(child: Text('请返回当前孩子的错题本重新选题。'))
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  Text(
                    _error ??
                        switch (_status) {
                          'failed' => '生成失败，可以重试同一份练习卷。',
                          'running' => '正在生成 · $_progress%',
                          'queued' => '已排队 · $_progress%',
                          _ => '正在提交选题…',
                        },
                  ),
                  if (failed)
                    OutlinedButton(
                      onPressed: _reading ? null : () => _refresh(retry: true),
                      child: const Text('重试同一份练习卷'),
                    )
                  else
                    const LinearProgressIndicator(),
                ],
              ),
      ),
    );
  }
}
