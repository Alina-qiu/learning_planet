import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../auth_family/application/auth_providers.dart';
import '../../auth_family/application/family_providers.dart';
import '../../auth_family/application/parent_child_access.dart';
import '../../auth_family/presentation/parent_mode_prompt.dart';
import '../../auth_family/presentation/app_sign_out.dart';
import '../../auth_family/domain/family.dart' show ParentPinVerification;
import 'worksheet_screen.dart';

typedef ChildWorksheetQuestion = ({String id, String prompt});

final childWorksheetOwnerProvider = Provider.autoDispose
    .family<String?, ({String family, String child})>((ref, target) {
      final owner = ref.watch(authAccountIdProvider);
      if (owner == null || ref.watch(signingOutProvider)) return null;
      final directory = ref.watch(familiesProvider);
      if (directory.hasError) return null;
      final children = directory.valueOrNull?.expand(
        (family) => family.children,
      );
      if (children == null || children.isEmpty) return null;
      final selected = ref.watch(selectedChildIdProvider);
      final home = children.firstWhere(
        (item) => item.id == selected,
        orElse: () => children.first,
      );
      return home.familyId == target.family && home.id == target.child
          ? owner
          : null;
    });

class ChildWorksheetScreen extends ConsumerStatefulWidget {
  const ChildWorksheetScreen({
    required this.target,
    required this.owner,
    required this.questions,
    super.key,
  });

  final ({String family, String child}) target;
  final String owner;
  // This ordered draft belongs to the active child and survives a return to the picker.
  final List<ChildWorksheetQuestion> questions;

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

  Future<void> _handoff() async {
    if (!_current || _busy || widget.questions.isEmpty) return;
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
      final ids = [for (final item in widget.questions) item.id];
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
    if (!_current || _busy) return;
    final items = widget.questions;
    final from = items.indexOf(question), to = from + offset;
    if (from < 0 || to < 0 || to >= items.length) return;
    setState(() {
      items.removeAt(from);
      items.insert(to, question);
    });
  }

  Widget _questionTile(int index) {
    final question = widget.questions[index];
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
                IconButton(
                  tooltip: '上移第${index + 1}题',
                  onPressed: _busy || index == 0
                      ? null
                      : () => _move(question, -1),
                  icon: const Icon(Icons.arrow_upward),
                ),
                IconButton(
                  tooltip: '下移第${index + 1}题',
                  onPressed: _busy || index == widget.questions.length - 1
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
                            setState(() => widget.questions.remove(question));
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
    final items = widget.questions;
    final visible = ref.watch(access) == widget.owner && !_closed;
    return Scaffold(
      appBar: AppBar(title: const Text('我的练习卷')),
      bottomNavigationBar: visible
          ? SafeArea(
              top: false,
              minimum: const EdgeInsets.all(8),
              child: FilledButton.icon(
                onPressed: _busy || items.isEmpty ? null : _handoff,
                icon: const Icon(Icons.picture_as_pdf),
                label: const Text('请家长生成 PDF'),
              ),
            )
          : null,
      body: !visible
          ? const Center(child: Text('请返回当前孩子的错题本重新选题。'))
          : SafeArea(
              bottom: false,
              child: items.isEmpty
                  ? const Center(child: Text('练习卷还没有题目，请返回选题。'))
                  : ListView.builder(
                      itemCount: items.length,
                      itemBuilder: (_, index) => _questionTile(index),
                    ),
            ),
    );
  }
}
