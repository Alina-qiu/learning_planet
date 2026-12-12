import 'dart:async';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:printing/printing.dart';
import 'package:uuid/uuid.dart';
import '../../auth_family/application/family_providers.dart';
import '../../auth_family/application/parent_child_access.dart';
import '../data/worksheet_repository.dart';
import '../data/child_worksheet_access.dart';
import '../data/child_worksheet_repository.dart';

enum WorksheetExportAction { save, print, share }

abstract interface class WorksheetOutput {
  Future<bool> run(
    WorksheetExportAction action,
    Uint8List bytes,
    String filename,
    String request, {
    Duration? remaining,
  });
  Future<void> cancel(String request);
}

class NativeWorksheetOutput implements WorksheetOutput {
  static const _channel = MethodChannel('learning_planet/worksheet_share');
  bool get _mobile =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);

  @override
  Future<bool> run(
    WorksheetExportAction action,
    Uint8List bytes,
    String filename,
    String request, {
    Duration? remaining,
  }) async {
    if (remaining != null && remaining.inMilliseconds <= 0) return false;
    if (!_mobile) {
      return switch (action) {
        WorksheetExportAction.save =>
          await FilePicker.saveFile(
                fileName: filename,
                bytes: bytes,
                mimeType: 'application/pdf',
                dialogTitle: '保存原始 PDF',
              ) !=
              null,
        WorksheetExportAction.print => Printing.layoutPdf(
          name: filename,
          onLayout: (_) async => bytes,
          dynamicLayout: false,
        ),
        WorksheetExportAction.share => Printing.sharePdf(
          bytes: bytes,
          filename: filename,
        ),
      };
    }
    final file = RegExp(
      r'^worksheet-([a-fA-F0-9-]{36})\.pdf$',
    ).firstMatch(filename);
    if (file == null) throw ArgumentError('试卷编号无效');
    return await _channel.invokeMethod<bool>(action.name, {
          'request': request,
          'job': file.group(1),
          'filename': filename,
          'bytes': bytes,
          if (remaining != null) 'remainingMs': remaining.inMilliseconds,
        }) ??
        false;
  }

  @override
  Future<void> cancel(String request) async {
    if (_mobile) {
      await _channel.invokeMethod<void>('cancel', {'request': request});
    }
  }
}

final worksheetOutputProvider = Provider<WorksheetOutput>(
  (_) => NativeWorksheetOutput(),
);
final worksheetPreviewBuilderProvider = Provider<Widget Function(Uint8List)>(
  (_) =>
      (bytes) => PdfPreview(
        build: (_) async => bytes,
        canChangeOrientation: false,
        canChangePageFormat: false,
        canDebug: false,
        allowPrinting: false,
        allowSharing: false,
        useActions: false,
        dynamicLayout: false,
      ),
);

final _childPdfBytesProvider = FutureProvider.autoDispose
    .family<
      Uint8List,
      ({String job, String child, String family, String owner})
    >((ref, file) {
      final target = (family: file.family, child: file.child);
      if (ref.watch(childWorksheetOwnerProvider(target)) != file.owner) {
        throw StateError('孩子或账号已变化');
      }
      return ref
          .watch(childWorksheetRepositoryProvider)
          .download(file.child, file.job);
    });

class WorksheetPdfScreen extends StatelessWidget {
  const WorksheetPdfScreen({
    required this.id,
    required this.familyId,
    required this.childId,
    super.key,
  }) : childOwner = null;
  const WorksheetPdfScreen.child({
    required this.id,
    required this.familyId,
    required this.childId,
    required String owner,
    super.key,
  }) : childOwner = owner;
  final String id, familyId, childId;
  final String? childOwner;

  @override
  Widget build(BuildContext context) {
    final target = (family: familyId, child: childId);
    return _PdfPreview(
      id: id,
      target: target,
      childOwner: childOwner,
      key: ValueKey((id, target, childOwner)),
    );
  }
}

class _PdfPreview extends ConsumerStatefulWidget {
  const _PdfPreview({
    required this.id,
    required this.target,
    required this.childOwner,
    super.key,
  });
  final String? childOwner;
  final String id;
  final ({String family, String child}) target;
  @override
  ConsumerState<_PdfPreview> createState() => _PdfPreviewState();
}

class _PdfPreviewState extends ConsumerState<_PdfPreview> {
  late final ParentChildAccess? _opened;
  bool _closed = false, _busy = false;
  ({WorksheetOutput output, String request, Timer? expires})? _pendingExport;

  void _cancelExport() {
    final pending = _pendingExport;
    _pendingExport = null;
    if (pending != null) {
      pending.expires?.cancel();
      pending.output.cancel(pending.request).ignore();
    }
  }

  @override
  void dispose() {
    _cancelExport();
    super.dispose();
  }

  Future<bool> _openSystemExport(
    WorksheetExportAction action,
    Uint8List bytes,
    String filename,
  ) async {
    final output = ref.read(worksheetOutputProvider);
    final request = const Uuid().v4();
    final remaining = _opened?.until.difference(
      ref.read(parentAuthorizationNowProvider)(),
    );
    if (remaining != null && remaining.inMilliseconds <= 0) return false;
    final expires = remaining == null ? null : Timer(remaining, _cancelExport);
    _pendingExport = (output: output, request: request, expires: expires);
    try {
      return await output.run(
        action,
        bytes,
        filename,
        request,
        remaining: remaining,
      );
    } finally {
      expires?.cancel();
      if (_pendingExport?.request == request) _pendingExport = null;
    }
  }

  @override
  void initState() {
    super.initState();
    _opened = widget.childOwner == null
        ? ref.read(parentChildAccessProvider(widget.target))
        : null;
  }

  bool get _allowed =>
      mounted &&
      !_closed &&
      (widget.childOwner != null
          ? ref.read(childWorksheetOwnerProvider(widget.target)) ==
                widget.childOwner
          : hasParentChildAccess(ref, widget.target, _opened));

  Future<void> _export(Uint8List bytes, WorksheetExportAction action) async {
    final route = ModalRoute.of(context);
    if (_busy || !_allowed || route?.isCurrent != true) return;
    setState(() => _busy = true);
    try {
      final current = widget.childOwner == null
          ? await ref
                .read(worksheetRepositoryProvider)
                .download(widget.id, widget.target.child)
          : await ref
                .read(childWorksheetRepositoryProvider)
                .download(widget.target.child, widget.id);
      if (!_allowed || route?.isCurrent != true) return;
      if (!listEqualsBytes(current, bytes)) throw StateError('文件已改变，请重新打开预览');
      final success = await _openSystemExport(
        action,
        bytes,
        'worksheet-${widget.id}.pdf',
      );
      if (mounted && _allowed && route?.isCurrent == true) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(success ? '已交给系统处理原始 PDF' : '已取消')),
        );
      }
    } catch (error) {
      if (mounted && isWorksheetFileUnavailable(error)) {
        setState(() => _closed = true);
      } else if (mounted && _allowed && route?.isCurrent == true) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('操作失败：$error')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    void close() {
      if (_closed) return;
      _cancelExport();
      setState(() => _closed = true);
    }

    final owner = widget.childOwner;
    final AutoDisposeFutureProvider<Uint8List>? bytesProvider;
    if (owner != null) {
      ref.listen(childWorksheetOwnerProvider(widget.target), (_, current) {
        if (current != owner) close();
      });
      bytesProvider = _childPdfBytesProvider((
        job: widget.id,
        child: widget.target.child,
        family: widget.target.family,
        owner: owner,
      ));
    } else {
      ref.listen(parentChildAccessProvider(widget.target), (_, access) {
        if (access != _opened) close();
      });
      final access = _opened;
      bytesProvider = access == null
          ? null
          : worksheetBytesProvider((
              job: widget.id,
              child: widget.target.child,
              access: access,
            ));
    }
    return Scaffold(
      appBar: AppBar(title: const Text('A4 PDF 预览')),
      body: !_allowed || bytesProvider == null
          ? const Center(child: Text('当前试卷不可访问，请返回检查孩子、家长授权或文件状态'))
          : ref
                .watch(bytesProvider)
                .when(
                  loading: () =>
                      const Center(child: CircularProgressIndicator()),
                  error: (error, _) => Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('PDF读取失败：$error'),
                        TextButton(
                          onPressed: () => ref.invalidate(bytesProvider!),
                          child: const Text('重试下载'),
                        ),
                      ],
                    ),
                  ),
                  data: (bytes) => SafeArea(
                    top: false,
                    child: Column(
                      children: [
                        Padding(
                          padding: const EdgeInsets.all(8),
                          child: Text(
                            owner == null
                                ? '预览、打印、保存和分享使用同一份服务端 PDF，不在设备上重新排版。导出的副本可能含答案，请谨慎分享。'
                                : '这份练习卷只包含题目。预览、下载、打印和分享均使用同一份 PDF。',
                          ),
                        ),
                        Wrap(
                          spacing: 12,
                          children: [
                            TextButton.icon(
                              onPressed: _busy
                                  ? null
                                  : () => _export(
                                      bytes,
                                      WorksheetExportAction.save,
                                    ),
                              icon: const Icon(Icons.download),
                              label: const Text('下载保存'),
                            ),
                            TextButton.icon(
                              onPressed: _busy
                                  ? null
                                  : () => _export(
                                      bytes,
                                      WorksheetExportAction.print,
                                    ),
                              icon: const Icon(Icons.print),
                              label: const Text('打印'),
                            ),
                            TextButton.icon(
                              onPressed: _busy
                                  ? null
                                  : () => _export(
                                      bytes,
                                      WorksheetExportAction.share,
                                    ),
                              icon: const Icon(Icons.share),
                              label: const Text('分享文件'),
                            ),
                          ],
                        ),
                        if (_busy) const Text('正在核对授权并打开系统操作…'),
                        Expanded(
                          child: ref.watch(worksheetPreviewBuilderProvider)(
                            bytes,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
    );
  }
}

bool listEqualsBytes(Uint8List left, Uint8List right) {
  if (left.length != right.length) return false;
  for (var i = 0; i < left.length; i++) {
    if (left[i] != right[i]) return false;
  }
  return true;
}
