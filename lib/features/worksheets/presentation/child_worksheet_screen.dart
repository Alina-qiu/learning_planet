import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../auth_family/application/auth_providers.dart';
import '../../auth_family/application/family_providers.dart';
import '../../auth_family/application/parent_child_access.dart';
import '../../auth_family/presentation/parent_mode_prompt.dart';
import '../../auth_family/presentation/app_sign_out.dart';
import '../../auth_family/domain/family.dart' show ParentPinVerification;
import 'package:flutter/foundation.dart' show listEquals;
import '../data/child_worksheet_access.dart';
import '../data/child_worksheet_receipts.dart';
import 'child_worksheet_job_screen.dart';
import 'worksheet_screen.dart';

typedef ChildWorksheetQuestion = ({String id, String prompt});

class ChildWorksheetDraft {
  final questions = <ChildWorksheetQuestion>[];
  ChildWorksheetRequest? _request;

  ChildWorksheetRequest request() {
    final ids = [for (final item in questions) item.id];
    final existing = _request;
    if (existing != null &&
        !existing.unavailable &&
        listEquals(ids, existing.questionIds)) {
      return existing;
    }
    return _request = ChildWorksheetRequest(ids);
  }
}

class ChildWorksheetScreen extends ConsumerStatefulWidget {
  const ChildWorksheetScreen({
    required this.target,
    required this.owner,
    required this.draft,
    super.key,
  });

  final ({String family, String child}) target;
  final String owner;
  final ChildWorksheetDraft draft;

  @override
  ConsumerState<ChildWorksheetScreen> createState() =>
      _ChildWorksheetScreenState();
}

class _ChildWorksheetScreenState extends ConsumerState<ChildWorksheetScreen> {
  bool _busy = false, _closed = false;

  bool get _current =>
      mounted &&
      !_closed &&
      ref.read(childWorksheetOwnerProvider(widget.target)) == widget.owner;

  Future<void> _generateChildPdf() async {
    if (!_current || _busy || widget.draft.questions.isEmpty) return;
    final request = widget.draft.request();
    final target = widget.target;
    final owner = widget.owner;
    setState(() => _busy = true);
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => ChildWorksheetJobScreen(
            target: target,
            owner: owner,
            request: request,
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handoff() async {
    if (!_current || _busy || widget.draft.questions.isEmpty) return;
    final navigator = Navigator.of(context);
    final container = ProviderScope.containerOf(context, listen: false);
    final target = widget.target;
    final owner = widget.owner;
    final revision = ref.read(parentAuthorizationRevisionProvider);
    ParentPinVerification? granted;
    setState(() => _busy = true);
    try {
      if (ref.read(activeParentFamilyProvider) != target.family) {
        await enterParentMode(
          context,
          ref,
          target.family,
          isCurrent: () => _current && ModalRoute.of(context)?.isActive == true,
          onAuthorized: (result) => granted = result,
        );
        if (granted == null) return;
      }
      if (!mounted || !_current || ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      final access = ref.read(parentChildAccessProvider(target));
      if (!hasParentChildAccess(ref, target, access)) return;
      final ids = [for (final item in widget.draft.questions) item.id];
      await navigator.push<void>(
        MaterialPageRoute(
          builder: (_) => WorksheetScreen(
            childId: target.child,
            familyId: target.family,
            initialQuestionIds: ids,
          ),
        ),
      );
    } finally {
      // The child preview can have been removed while the adult screen was open.
      // Only the grant established by this handoff belongs to this return.
      final grant = granted;
      if (navigator.mounted &&
          grant != null &&
          !container.read(signingOutProvider) &&
          container.read(authAccountIdProvider) == owner &&
          container.read(parentFamilyIdProvider) == target.family &&
          container.read(parentAuthorizationRevisionProvider) == revision &&
          container.read(parentAuthorizedUntilProvider) ==
              grant.authorizedUntil) {
        await exitParentMode(
          navigator.context,
          revoke: (repository) async {
            final deadline = grant.serverAuthorizedUntil;
            if (deadline != null) {
              await repository.releaseParentAuthorization(
                familyId: target.family,
                serverAuthorizedUntil: deadline,
              );
            }
          },
        );
      }
      if (mounted) setState(() => _busy = false);
    }
  }

  void _move(ChildWorksheetQuestion question, int offset) {
    if (!_current || _busy || offset == 0) return;
    final items = widget.draft.questions;
    final from = items.indexOf(question), to = from + offset;
    if (from < 0 || to < 0 || to >= items.length) return;
    setState(() {
      items.removeAt(from);
      items.insert(to, question);
    });
  }

  Widget _questionTile(int index) {
    final question = widget.draft.questions[index];
    return Card(
      key: ValueKey(question.id),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('${index + 1}. ${question.prompt}'),
            Wrap(
              alignment: WrapAlignment.end,
              children: [
                ReorderableDragStartListener(
                  index: index,
                  enabled: !_busy && widget.draft.questions.length > 1,
                  child: Tooltip(
                    message: '拖动第${index + 1}题排序',
                    child: const SizedBox.square(
                      dimension: 48,
                      child: Icon(Icons.drag_handle),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '上移第${index + 1}题',
                  onPressed: _busy || index == 0
                      ? null
                      : () => _move(question, -1),
                  icon: const Icon(Icons.arrow_upward),
                ),
                IconButton(
                  tooltip: '下移第${index + 1}题',
                  onPressed: _busy || index == widget.draft.questions.length - 1
                      ? null
                      : () => _move(question, 1),
                  icon: const Icon(Icons.arrow_downward),
                ),
                IconButton(
                  tooltip: '移除第${index + 1}题',
                  onPressed: _busy
                      ? null
                      : () {
                          if (_current) {
                            setState(
                              () => widget.draft.questions.remove(question),
                            );
                          }
                        },
                  icon: const Icon(Icons.remove_circle_outline),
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
    final access = childWorksheetOwnerProvider(widget.target);
    ref.listen(access, (_, next) {
      if (next != widget.owner) setState(() => _closed = true);
    });
    final items = widget.draft.questions;
    final visible = ref.watch(access) == widget.owner && !_closed;
    return Scaffold(
      appBar: AppBar(title: const Text('我的练习卷')),
      bottomNavigationBar: visible
          ? SafeArea(
              top: false,
              minimum: const EdgeInsets.all(8),
              child: Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: _busy || items.isEmpty
                        ? null
                        : _generateChildPdf,
                    icon: const Icon(Icons.picture_as_pdf),
                    label: const Text('生成无答案 PDF'),
                  ),
                  TextButton(
                    onPressed: _busy || items.isEmpty ? null : _handoff,
                    child: const Text('请家长设置答案和解析'),
                  ),
                ],
              ),
            )
          : null,
      body: !visible
          ? const Center(child: Text('请返回当前孩子的错题本重新选题。'))
          : SafeArea(
              bottom: false,
              child: items.isEmpty
                  ? const Center(child: Text('练习卷还没有题目，请返回选题。'))
                  : ReorderableListView.builder(
                      buildDefaultDragHandles: false,
                      itemCount: items.length,
                      // Flutter 3.38 passes the destination before removal.
                      // ignore: deprecated_member_use
                      onReorder: (from, to) {
                        if (to > from) to--;
                        _move(items[from], to - from);
                      },
                      itemBuilder: (_, index) => _questionTile(index),
                    ),
            ),
    );
  }
}
