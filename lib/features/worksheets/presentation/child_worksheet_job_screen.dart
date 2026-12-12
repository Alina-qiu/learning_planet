import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../data/child_worksheet_access.dart';
import '../data/child_worksheet_receipts.dart';
import '../data/child_worksheet_repository.dart';
import 'worksheet_pdf_screen.dart';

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
    if (!_allowed || _reading || widget.request.unavailable) return;
    _poll?.cancel();
    setState(() {
      _reading = true;
      _error = null;
    });
    final request = widget.request, child = widget.target.child;
    final scope = (
      owner: widget.owner,
      family: widget.target.family,
      child: child,
    );
    final receipts = ref.read(childWorksheetReceiptsProvider);
    try {
      if (receipts == null) {
        setState(() => _error = '本机记录暂不可用，请稍后再试。选题尚未提交。');
        return;
      }
      if (!request.saved) {
        try {
          await receipts.start(scope, request);
        } catch (_) {
          if (_allowed) setState(() => _error = '未能保存本机记录，请重试。选题尚未提交。');
          return;
        }
        if (!_allowed) return;
        ref.invalidate(latestChildWorksheetProvider(scope));
      }
      final repository = ref.read(childWorksheetRepositoryProvider);
      var id = request.jobId;
      if (id == null) {
        id = await repository.create(child, request.questionIds, request.key);
        if (!_allowed) return;
        if (id != request.key) throw StateError('练习卷回执不匹配');
        await receipts.acknowledge(scope, request);
        if (!_allowed) return;
        request.jobId = id;
        ref.invalidate(latestChildWorksheetProvider(scope));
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
    } catch (error) {
      if (!_allowed) return;
      if (isChildWorksheetRequestUnavailable(error)) {
        request.unavailable = true;
        setState(() => _error = '这份练习卷已过期、已移除或无法访问，请返回重新选题。');
        try {
          await receipts?.forget(scope, request);
        } catch (_) {
          // The next restore rechecks availability on the server before use.
        } finally {
          if (_allowed) ref.invalidate(latestChildWorksheetProvider(scope));
        }
      } else {
        setState(() => _error = '未能读取这份练习卷，请联网后再试。');
      }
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
                  if (widget.request.unavailable)
                    OutlinedButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('返回重新选题'),
                    )
                  else if (failed)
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
