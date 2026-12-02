import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:freezed_annotation/freezed_annotation.dart'
    show DeepCollectionEquality;
import '../../auth_family/application/family_providers.dart';
import '../../auth_family/application/parent_child_access.dart';
import '../../auth_family/presentation/child_profile_fields.dart'
    show textbookSubjects;
import '../data/ai_repository.dart';
import 'ai_settings_screen.dart';
import 'ai_submission_feedback.dart';

const aiReasonLabels = {
  'concept': '概念理解待核对',
  'calculation': '计算过程待核对',
  'reading': '审题过程待核对',
  'method': '解题方法待核对',
  'unknown': '暂无足够信息',
};
const aiDifficultyLabels = {
  'easy': '较容易',
  'medium': '中等',
  'hard': '较难',
  'unknown': '无法判断',
};

class AiAnalysisScreen extends ConsumerStatefulWidget {
  const AiAnalysisScreen({
    required this.familyId,
    required this.childId,
    required this.input,
    super.key,
  });
  final String familyId, childId;
  final Map<String, dynamic> input;
  @override
  ConsumerState<AiAnalysisScreen> createState() => _AiAnalysisScreenState();
}

class _AiAnalysisScreenState extends ConsumerState<AiAnalysisScreen> {
  Map<String, dynamic>? _settings, _draft, _receipt;
  bool _busy = false, _consent = false, _reviewed = false;
  bool _adoptSubject = false;
  String? _error, _closedMessage;
  String? _submissionDenial;
  late final ParentChildAccess? _openedAccess;
  ModalRoute<dynamic>? _route;
  ({String family, String child}) get _target =>
      (family: widget.familyId, child: widget.childId);
  bool get _allowed =>
      mounted &&
      _closedMessage == null &&
      hasParentChildAccess(ref, _target, _openedAccess);
  bool get _canAct => _allowed && _route?.isCurrent == true;
  AiRepository get _repo => ref.read(aiRepositoryProvider);
  Map<String, dynamic> get _input =>
      (_draft?['input'] as Map?)?.cast<String, dynamic>() ?? widget.input;
  bool get _same =>
      _input['kind'] == null &&
      _input['text'] == widget.input['text'] &&
      _input['subject'] == widget.input['subject'];
  @override
  void initState() {
    super.initState();
    _openedAccess = ref.read(parentChildAccessProvider(_target));
    Future.microtask(_load);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  @override
  void didUpdateWidget(AiAnalysisScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.familyId != widget.familyId ||
        oldWidget.childId != widget.childId ||
        oldWidget.input['text'] != widget.input['text'] ||
        oldWidget.input['subject'] != widget.input['subject']) {
      _close('当前审核的题目已变化，请返回并重新打开分类建议。');
    }
  }

  String get _accessMessage {
    final until = _openedAccess?.until;
    if (ref.read(activeParentFamilyProvider) != widget.familyId ||
        until != null &&
            !until.isAfter(ref.read(parentAuthorizationNowProvider)())) {
      return '家长授权已到期，请返回首页重新验证 PIN';
    }
    return '孩子、帐号或家长授权已变化，请返回并重新打开分类建议。';
  }

  void _close(String message) {
    if (!mounted || _closedMessage != null) return;
    setState(() {
      _closedMessage = message;
      _settings = _draft = _receipt = null;
      _consent = _reviewed = false;
      _adoptSubject = false;
      _error = null;
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy || !_canAct) return;
    setState(() {
      _busy = true;
      _error = null;
      _submissionDenial = null;
    });
    try {
      await action();
    } catch (error) {
      if (_canAct && isAiAccessDenied(error)) {
        _close('家长授权已到期，请返回首页重新验证 PIN');
      } else if (_canAct) {
        if (aiSubmissionDenialMessage(error) case final message?) {
          setState(() => _submissionDenial = message);
          return;
        }
        setState(() => _error = '未能确认结果，请检查网络、额度和家长授权，再核对原请求。不会自动再次发送。');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _load() => _run(() async {
    final settings = await _repo.context(widget.childId);
    if (!_canAct) return;
    final draft = await _repo.pending(widget.childId);
    if (!_canAct) return;
    setState(() {
      _settings = settings;
      _draft = draft;
      _receipt = null;
      _consent = _reviewed = false;
      _adoptSubject = false;
    });
    if (draft != null) await _inspect();
  });
  Future<void> _inspect() async {
    final receipt = await _repo.resolve(
      widget.childId,
      _draft!['request_id'] as String,
      'inspect',
    );
    if (!_canAct) return;
    setState(() {
      if (_receipt?['status'] != receipt['status'] ||
          !const DeepCollectionEquality().equals(
            _receipt?['result'],
            receipt['result'],
          )) {
        _reviewed = _adoptSubject = false;
      }
      _receipt = receipt;
    });
  }

  Future<void> _submit() => _run(() async {
    if (_input['kind'] != null ||
        !_consent ||
        _settings?['enabled'] != true ||
        _settings?['available'] != true) {
      return;
    }
    final consentedInput = _input;
    final draft =
        _draft ??
        await _repo.prepare(
          widget.familyId,
          widget.childId,
          widget.input,
          generation: _settings!['generation'] as int,
        );
    if (!_canAct) return;
    if (!const DeepCollectionEquality().equals(
      consentedInput,
      draft['input'],
    )) {
      setState(() {
        _draft = draft;
        _receipt = null;
        _consent = _reviewed = false;
        _adoptSubject = false;
        _error = '已恢复另一份待处理请求。请先核对原请求和发送内容，再决定是否发送。';
      });
      return;
    }
    setState(() => _draft = draft);
    await _inspect();
    if (!_canAct || _receipt?['status'] != 'unknown') return;
    final receipt = await _repo.resolve(
      widget.childId,
      draft['request_id'] as String,
      'submit',
    );
    if (_canAct) setState(() => _receipt = receipt);
  });
  Future<void> _end() async {
    if (!_canAct) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('结束本次分析'),
        content: const Text(
          '清除本服务保存的本次建议并阻止迟到结果；已经保存到题库的题目会保留。已发送的请求无法撤回，预算占用不会退回。之后如再次发送，会作为新请求计入额度。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('返回'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认结束'),
          ),
        ],
      ),
    );
    if (yes != true || !_canAct) return;
    await _run(() async {
      await _repo.dismiss(widget.childId, _draft!['request_id'] as String);
      if (_canAct) {
        setState(() {
          _draft = null;
          _receipt = null;
          _consent = false;
          _reviewed = false;
          _adoptSubject = false;
        });
      }
    });
  }

  Future<void> _apply() => _run(() async {
    if ((!_reviewed && !_adoptSubject) || !_same) return;
    // Recheck server state: another parent may have disabled AI or removed output.
    await _inspect();
    if (!_canAct ||
        (!_reviewed && !_adoptSubject) ||
        _receipt?['status'] != 'completed' ||
        _receipt?['result'] == null) {
      return;
    }
    final current = Map<String, dynamic>.from(_receipt!['result'] as Map);
    if ((current['safety_flags'] as List).isNotEmpty) return;
    await _repo.dismiss(widget.childId, _draft!['request_id'] as String);
    if (mounted && _canAct) {
      Navigator.pop(context, {
        'input': _input,
        'result': current,
        'apply_details': _reviewed,
        if (_adoptSubject) 'adopted_subject': _subjectSuggestion?.value,
      });
    }
  });

  ({String value, double confidence})? get _subjectSuggestion {
    final subject = _receipt?['result']?['structured_output']?['subject'];
    if (subject case {'value': String value, 'confidence': num confidence}
        when textbookSubjects.containsKey(value) &&
            confidence >= 0 &&
            confidence <= 1) {
      return (value: value, confidence: confidence.toDouble());
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(parentChildAccessProvider(_target), (_, access) {
      if (access != _openedAccess) _close(_accessMessage);
    });
    final result = (_receipt?['result'] as Map?)?.cast<String, dynamic>();
    final output = result?['structured_output'] as Map?;
    final flags = result?['safety_flags'] as List? ?? [];
    final subject = _subjectSuggestion;
    final status = _receipt?['status'];
    final confidence = (result?['confidence'] as num?)?.toDouble() ?? 0;
    final ready =
        _input['kind'] == null &&
        status == 'completed' &&
        output != null &&
        flags.isEmpty;
    return Scaffold(
      appBar: AppBar(title: const Text('AI 分类建议')),
      body: !_allowed
          ? Center(child: Text(_closedMessage ?? _accessMessage))
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (_busy) const LinearProgressIndicator(),
                if (_error != null) Text(_error!),
                const Text(
                  '发送前请删除姓名、学校、班级、联系方式等隐私。只发送下方文字、学科及孩子年级；不发送照片、昵称、答案和学习记录。',
                ),
                if (!_same)
                  const Text(
                    '正在恢复之前的请求，与当前编辑内容不同。分类、相似题或周报请返回对应页面核对，或结束原请求后再继续。',
                  ),
                SelectableText(
                  _input['text'] as String? ?? '当前为学习周报请求，请返回周报查看。',
                ),
                if (_settings != null)
                  Text('年级：${_settings!['grade']}（按当前孩子档案）'),
                if (_input['subject'] != null)
                  Text('学科：${textbookSubjects[_input['subject']]}'),
                const Text('第三方模型可能保留安全审查记录。AI 会出错；错因仅是候选，需要结合作答判断。'),
                if (aiAvailabilityMessage(_settings) case final message?)
                  Text('${message}可继续手工录题。'),
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () async {
                          if (!_canAct) return;
                          await Navigator.push(
                            context,
                            MaterialPageRoute<void>(
                              builder: (_) =>
                                  AiSettingsScreen(familyId: widget.familyId),
                            ),
                          );
                          if (_canAct) await _load();
                        },
                  child: const Text('查看 AI 与隐私设置'),
                ),
                if (_draft == null || status == 'unknown') ...[
                  CheckboxListTile(
                    value: _consent,
                    onChanged: _busy
                        ? null
                        : (v) => setState(() => _consent = v!),
                    title: const Text('我已去除隐私信息，同意发送这些文字进行本次分析'),
                  ),
                  FilledButton(
                    onPressed:
                        _busy ||
                            _input['kind'] != null ||
                            !_consent ||
                            _settings?['enabled'] != true ||
                            _settings?['available'] != true
                        ? null
                        : _submit,
                    child: const Text('发送本次分析'),
                  ),
                ],
                if (_draft != null) ...[
                  if (_submissionDenial case final message?)
                    Semantics(liveRegion: true, child: Text(message)),
                  Text(
                    '请求状态：${{'unknown': '尚未收到处理回执', 'running': '处理中或结果尚未确认', 'completed': '建议待审核', 'failed': '未获得有效建议', 'cancelled': '已结束', 'discarded': '结果已清除', 'expired': '建议已过期'}[status] ?? '需要核对'}',
                  ),
                  if (status == 'running')
                    const Text('可稍后核对。即使离开页面也不会自动重复发送；长时间无结果可结束本次请求。'),
                  OutlinedButton(
                    onPressed: _busy ? null : () => _run(_inspect),
                    child: const Text('核对原请求'),
                  ),
                ],
                if (flags.isNotEmpty)
                  const Text(
                    '这次内容不适合继续生成普通学习建议，请由家长核对。若涉及受伤、自伤、暴力或欺凌，请让孩子及时向身边可信任的成年人求助。',
                  ),
                if (ready) ...[
                  Text(
                    '建议知识点：${(output['knowledge_points'] as List).join('、')}',
                  ),
                  Text(
                    '参考难度：${aiDifficultyLabels[output['difficulty']]}（仅供审核）',
                  ),
                  Text(
                    '候选错因：${(output['error_reasons'] as List).map((v) => aiReasonLabels[v]).join('、')}',
                  ),
                  Text(
                    '模型置信度：${(confidence * 100).round()}%${confidence < .8 ? ' · 低置信，须逐项核对' : ' · 仍需家长核对'}',
                  ),
                  const Text('勾选要填入草稿的建议。未勾选的字段保留原值，返回后仍可修改并保存。'),
                  if (subject != null)
                    CheckboxListTile(
                      value: _adoptSubject,
                      onChanged: _busy
                          ? null
                          : (v) => setState(() => _adoptSubject = v!),
                      title: Text(
                        '已核对并采纳建议学科：${textbookSubjects[subject.value]}',
                      ),
                      subtitle: Text(
                        '学科置信度：${(subject.confidence * 100).round()}%${subject.confidence < .8 ? ' · 低置信，请对照题目核对学科' : ''}',
                        style: subject.confidence < .8
                            ? TextStyle(
                                color: Theme.of(context).colorScheme.error,
                              )
                            : null,
                      ),
                    ),
                  CheckboxListTile(
                    value: _reviewed,
                    onChanged: _busy
                        ? null
                        : (v) => setState(() => _reviewed = v!),
                    title: const Text('我已逐项核对建议，并确认候选错因适用于这道题'),
                    subtitle: const Text('将建议的知识点和候选错因填入草稿。'),
                  ),
                  FilledButton(
                    onPressed: _busy || (!_reviewed && !_adoptSubject) || !_same
                        ? null
                        : _apply,
                    child: const Text('采纳到当前草稿'),
                  ),
                ],
                if (_draft != null)
                  TextButton(
                    onPressed: _busy ? null : _end,
                    child: const Text('结束并清除本次建议'),
                  ),
                if (_settings == null)
                  OutlinedButton(
                    onPressed: _busy ? null : _load,
                    child: const Text('重新加载'),
                  ),
              ],
            ),
    );
  }
}
