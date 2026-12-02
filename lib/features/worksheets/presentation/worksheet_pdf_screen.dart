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

abstract interface class WorksheetOutput {
  Future<bool> save(Uint8List bytes, String filename);
  Future<bool> print(Uint8List bytes, String filename);
  Future<bool> share(Uint8List bytes, String filename);
}

abstract interface class CancellableWorksheetShare {
  Future<bool> shareRequest(Uint8List bytes, String filename, String request);
  Future<void> cancelShare(String request);
}

class NativeWorksheetOutput
    implements WorksheetOutput, CancellableWorksheetShare {
  static const _shareChannel = MethodChannel('learning_planet/worksheet_share');
  @override
  Future<bool> save(Uint8List bytes, String filename) async =>
      await FilePicker.saveFile(
        fileName: filename,
        bytes: bytes,
        mimeType: 'application/pdf',
        dialogTitle: '保存原始 PDF',
      ) !=
      null;
  @override
  Future<bool> print(Uint8List bytes, String filename) => Printing.layoutPdf(
    name: filename,
    onLayout: (_) async => bytes,
    dynamicLayout: false,
  );
  @override
  Future<bool> share(Uint8List bytes, String filename) =>
      shareRequest(bytes, filename, const Uuid().v4());

  @override
  Future<bool> shareRequest(
    Uint8List bytes,
    String filename,
    String request,
  ) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) {
      return Printing.sharePdf(bytes: bytes, filename: filename);
    }
    final file = RegExp(
      r'^worksheet-([a-fA-F0-9-]{36})\.pdf$',
    ).firstMatch(filename);
    if (file == null) throw ArgumentError('试卷编号无效');
    return await _shareChannel.invokeMethod<bool>('share', {
          'request': request,
          'job': file.group(1),
          'bytes': bytes,
        }) ??
        false;
  }

  @override
  Future<void> cancelShare(String request) async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      await _shareChannel.invokeMethod<void>('cancel', {'request': request});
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
  ({CancellableWorksheetShare output, String request, Timer? expires})? _share;

  void _cancelShare() {
    final share = _share;
    _share = null;
    if (share != null) {
      share.expires?.cancel();
      share.output.cancelShare(share.request).ignore();
    }
  }

  @override
  void dispose() {
    _cancelShare();
    super.dispose();
  }

  Future<bool> _sharePdf(
    WorksheetOutput output,
    Uint8List bytes,
    String filename,
  ) async {
    if (output is! CancellableWorksheetShare) {
      return output.share(bytes, filename);
    }
    final target = output as CancellableWorksheetShare;
    final request = const Uuid().v4();
    final until = _opened?.until;
    final expires = until == null
        ? null
        : Timer(
            until.difference(ref.read(parentAuthorizationNowProvider)()),
            _cancelShare,
          );
    _share = (output: target, request: request, expires: expires);
    try {
      return await target.shareRequest(bytes, filename, request);
    } finally {
      expires?.cancel();
      if (_share?.request == request) _share = null;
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

  Future<void> _export(Uint8List bytes, String action) async {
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
      final output = ref.read(worksheetOutputProvider),
          filename = 'worksheet-${widget.id}.pdf';
      final success = await (action == 'save'
          ? output.save(bytes, filename)
          : action == 'print'
          ? output.print(bytes, filename)
          : _sharePdf(output, bytes, filename));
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
      _cancelShare();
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
                                  : () => _export(bytes, 'save'),
                              icon: const Icon(Icons.download),
                              label: const Text('下载保存'),
                            ),
                            TextButton.icon(
                              onPressed: _busy
                                  ? null
                                  : () => _export(bytes, 'print'),
                              icon: const Icon(Icons.print),
                              label: const Text('打印'),
                            ),
                            TextButton.icon(
                              onPressed: _busy
                                  ? null
                                  : () => _export(bytes, 'share'),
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
