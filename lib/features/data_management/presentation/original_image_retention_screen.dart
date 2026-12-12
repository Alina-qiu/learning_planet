import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import '../../auth_family/application/auth_providers.dart';
import '../../auth_family/application/family_providers.dart';
import '../data/original_image_retention.dart';

typedef _ParentSession = ({
  String family,
  String owner,
  int revision,
  DateTime until,
});

final _sessionProvider = Provider.autoDispose.family<_ParentSession?, String>((
  ref,
  family,
) {
  final owner = ref.watch(authAccountIdProvider);
  final until = ref.watch(parentAuthorizedUntilProvider);
  if (ref.watch(signingOutProvider) ||
      ref.watch(activeParentFamilyProvider) != family ||
      owner == null ||
      until == null) {
    return null;
  }
  return (
    family: family,
    owner: owner,
    revision: ref.watch(parentAuthorizationRevisionProvider),
    until: until,
  );
});

class OriginalImageRetentionScreen extends ConsumerStatefulWidget {
  const OriginalImageRetentionScreen({required this.familyId, super.key});
  final String familyId;

  @override
  ConsumerState<OriginalImageRetentionScreen> createState() =>
      _OriginalImageRetentionState();
}

class _OriginalImageRetentionState
    extends ConsumerState<OriginalImageRetentionScreen> {
  late final _ParentSession? _opened;
  OriginalImageRetention? _current;
  int? _selection;
  bool _busy = false;
  bool _closed = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _opened = ref.read(_sessionProvider(widget.familyId));
    Future.microtask(_load);
  }

  bool get _allowed =>
      mounted &&
      !_closed &&
      _opened != null &&
      ref.read(_sessionProvider(widget.familyId)) == _opened &&
      _opened.until.isAfter(ref.read(parentAuthorizationNowProvider)());

  Future<void> _request(
    Future<OriginalImageRetention> Function() request, {
    bool saving = false,
  }) async {
    if (!_allowed || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await request();
      if (!mounted || !_allowed) return;
      setState(() {
        _current = result;
        _selection = result.days;
      });
      if (saving) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('原图保留期限已保存')));
      }
    } catch (error) {
      if (!_allowed) return;
      setState(() {
        _current = null;
        if (error is PostgrestException && error.code == 'PT409') {
          _error = '其他家长已修改保留期限，请刷新后重新选择。';
        } else {
          _error = saving
              ? '保存结果待核对。请联网刷新，再决定是否调整。'
              : '无法读取原图设置。请检查网络和家庭权限后刷新。';
        }
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _load() => _request(
    () => ref
        .read(originalImageRetentionRepositoryProvider)
        .load(widget.familyId),
  );

  Future<void> _save() async {
    final before = _current;
    final days = _selection;
    if (!_allowed ||
        _busy ||
        before == null ||
        !before.canEdit ||
        before.days == days) {
      return;
    }
    if (days != null && (before.days == null || before.days! > days)) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('缩短原图保留期限？'),
          content: Text('已保存满 $days 天的错题原图也会进入清理队列。进入队列后无法撤回，清理后无法恢复。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认缩短'),
            ),
          ],
        ),
      );
      if (confirmed != true || !_allowed || _current != before) return;
    }
    await _request(
      () =>
          ref.read(originalImageRetentionRepositoryProvider).save(before, days),
      saving: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(_sessionProvider(widget.familyId), (_, current) {
      if (current != _opened && !_closed) {
        setState(() {
          _closed = true;
          _current = null;
        });
      }
    });
    final policy = _current;
    return Scaffold(
      appBar: AppBar(title: const Text('错题原图保留期限')),
      body: !_allowed
          ? const Center(child: Text('请返回家庭设置重新验证家长 PIN'))
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                const Text(
                  '本家庭默认长期保存错题原图。选择天数后，服务端从原图上传之日算起，自动清理已存为错题的到期原图。裁切处理图、题目和复习记录会保留。',
                ),
                if (_busy) const LinearProgressIndicator(),
                if (_error != null) Text(_error!),
                if (policy != null) ...[
                  const SizedBox(height: 16),
                  DropdownButtonFormField<int>(
                    key: ValueKey(policy.version),
                    initialValue: _selection ?? 0,
                    decoration: const InputDecoration(labelText: '保留原图'),
                    items: [
                      const DropdownMenuItem(value: 0, child: Text('长期保存')),
                      for (final days in originalRetentionDays)
                        DropdownMenuItem(value: days, child: Text('$days 天')),
                    ],
                    onChanged: _busy || !policy.canEdit
                        ? null
                        : (v) => setState(() => _selection = v == 0 ? null : v),
                  ),
                  const SizedBox(height: 12),
                  if (policy.canEdit)
                    FilledButton(
                      onPressed: _busy || _selection == policy.days
                          ? null
                          : _save,
                      child: const Text('保存原图设置'),
                    )
                  else
                    const Text('家庭管理员可以修改保留期限。'),
                ],
                TextButton(
                  onPressed: _busy ? null : _load,
                  child: const Text('刷新原图设置'),
                ),
              ],
            ),
    );
  }
}
