import 'dart:async';
import 'dart:convert';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:learning_planet/app/theme.dart';
import 'package:learning_planet/features/wrong_questions/presentation/review_question_editor.dart';
import 'package:learning_planet/core/offline/offline_store.dart';
import 'package:learning_planet/features/ai/data/ai_repository.dart';
import 'package:learning_planet/features/ai/presentation/ai_analysis_screen.dart';
import 'package:learning_planet/features/ai/presentation/ai_settings_screen.dart';
import 'package:learning_planet/features/ai/presentation/ai_submission_feedback.dart';
import 'package:learning_planet/features/auth_family/application/auth_providers.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/auth_family/domain/family.dart'
    as domain;

const question = {'text': '8 + 7 = ?', 'subject': 'math'};
Map<String, dynamic> policy() => {
  'enabled': true,
  'available': true,
  'can_manage': true,
  'version': 1,
  'monthly_limit': 100,
  'budget_cents': 10000,
  'retention_days': 7,
  'requests': 0,
  'reserved_cents': 0,
  'reserve_cents': 100,
};
Map<String, dynamic> output({List<String> flags = const []}) => {
  'model_version': 'test-model',
  'prompt_version': 'question-structure-v1',
  'confidence': .6,
  'raw_output': 'raw',
  'structured_output': {
    'knowledge_points': ['进位加法'],
    'difficulty': 'easy',
    'error_reasons': ['calculation'],
  },
  'safety_flags': flags,
};

Map<String, dynamic> classified(String value, double confidence) => {
  ...output(),
  'prompt_version': 'question-structure-v2',
  'confidence': .95,
  'structured_output': {
    ...output()['structured_output'] as Map,
    'subject': {'value': value, 'confidence': confidence},
  },
};

class FakeAi implements AiRepository {
  Map<String, dynamic> config = policy();
  Map<String, dynamic>? draft;
  Map<String, dynamic>? result;
  String status = 'unknown';
  int submits = 0, ends = 0;
  bool loseReply = false, failEnd = false;
  Object? submitError;
  final operations = <String>[];
  @override
  Future<Map<String, dynamic>> settings(String id) async => {...config};
  @override
  Future<Map<String, dynamic>> context(String id) async => {
    ...config,
    'generation': 0,
    'grade': 2,
  };
  @override
  Future<Map<String, dynamic>> updateSettings(
    String id,
    int version,
    Map<String, dynamic> value,
  ) async {
    config = {...config, ...value, 'version': version + 1};
    return {...config};
  }

  @override
  Future<Map<String, dynamic>?> pending(String id) async => draft;
  @override
  Future<Map<String, dynamic>> prepare(
    String familyId,
    String childId,
    Map<String, dynamic> input, {
    int generation = 0,
  }) async => draft ??= {
    'request_id': 'request',
    'family_id': familyId,
    'child_id': childId,
    'generation': generation,
    'input': Map<String, dynamic>.from(input),
  };
  @override
  Future<Map<String, dynamic>> resolve(
    String childId,
    String id,
    String operation,
  ) async {
    operations.add(operation);
    if (operation == 'submit') {
      submits++;
      if (submitError case final error?) throw error;
      status = 'completed';
      result = output();
      if (loseReply) {
        loseReply = false;
        throw StateError('lost reply');
      }
    }
    return {
      'request_id': id,
      'child_id': childId,
      'status': status,
      'result': result,
    };
  }

  @override
  Future<void> dismiss(String childId, String id) async {
    if (failEnd) throw StateError('offline');
    ends++;
    draft = null;
    result = null;
    status = 'discarded';
  }
}

class _GatedAi extends FakeAi {
  Completer<void>? inspectGate;
  Completer<void>? dismissGate;
  Object? inspectError;

  @override
  Future<Map<String, dynamic>> resolve(
    String childId,
    String id,
    String operation,
  ) async {
    final receipt = await super.resolve(childId, id, operation);
    if (operation == 'inspect') {
      await inspectGate?.future;
      if (inspectError case final error?) throw error;
    }
    return receipt;
  }

  @override
  Future<void> dismiss(String childId, String id) async {
    await super.dismiss(childId, id);
    await dismissGate?.future;
  }
}

final parent = StateProvider<String?>((ref) => 'family');
final _account = StateProvider<String?>((ref) => 'parent');
final _clock = StateProvider<DateTime>((ref) => DateTime.utc(2026));
final _directory = StateProvider<List<domain.Family>>(
  (ref) => const [
    domain.Family(
      id: 'family',
      name: '测试家庭',
      timezone: 'Asia/Shanghai',
      children: [
        domain.ChildProfile(
          id: 'child',
          familyId: 'family',
          nickname: '大宝',
          grade: 2,
        ),
        domain.ChildProfile(
          id: 'sibling',
          familyId: 'family',
          nickname: '二宝',
          grade: 1,
        ),
      ],
    ),
  ],
);

List<Override> analysisEntryOverrides({
  bool includeAccount = true,
  DateTime Function()? now,
}) => [
  if (includeAccount)
    authAccountIdProvider.overrideWith((ref) => ref.watch(_account)),
  familiesProvider.overrideWith((ref) => ref.watch(_directory)),
  parentAuthorizedUntilProvider.overrideWith((ref) => DateTime.utc(2026, 1, 2)),
  parentAuthorizationNowProvider.overrideWith(
    (ref) => now ?? () => ref.read(_clock),
  ),
];

List<Override> _overrides(FakeAi repo) => [
  ...analysisEntryOverrides(),
  aiRepositoryProvider.overrideWithValue(repo),
  activeParentFamilyProvider.overrideWith((ref) => ref.watch(parent)),
];

Widget app(FakeAi repo, Widget home, {ProviderContainer? container}) {
  final child = MaterialApp(theme: buildAppTheme(), home: home);
  return container == null
      ? ProviderScope(overrides: _overrides(repo), child: child)
      : UncontrolledProviderScope(container: container, child: child);
}

const screen = AiAnalysisScreen(
  familyId: 'family',
  childId: 'child',
  input: question,
);
Future<void> tap(WidgetTester tester, String text) async {
  final finder = find.text(text);
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> startAction(WidgetTester tester, String label) async {
  final button = find.text(label);
  await tester.ensureVisible(button);
  await tester.tap(button);
  await tester.pump();
}

Future<_GatedAi> _reviewable() async {
  final repo = _GatedAi();
  await repo.prepare('family', 'child', question);
  repo.status = 'completed';
  repo.result = output();
  return repo;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final (code, message) in [
    ('AI_LIMIT_REACHED', '剩余预算不足'),
    ('AI_DISABLED', '家庭 AI 已关闭'),
    ('AI_UNAVAILABLE', '模型服务暂不可用'),
  ]) {
    testWidgets('classification shows pre-dispatch denial $code', (
      tester,
    ) async {
      final repo = FakeAi()
        ..submitError = FunctionException(
          status: 403,
          details: {'error': code},
        );
      await tester.pumpWidget(app(repo, screen));
      await tester.pumpAndSettle();
      await tap(tester, '我已去除隐私信息，同意发送这些文字进行本次分析');
      await tap(tester, '发送本次分析');
      expect(find.textContaining(message), findsWidgets);
      expect(find.textContaining('未能确认结果'), findsNothing);
      expect(repo.draft?['input'], question);
      await tap(tester, '核对原请求');
      expect(repo.operations, ['inspect', 'submit', 'inspect']);
      expect(repo.ends, 0);
    });
  }
  testWidgets('both local settings explain why AI is idle before a request', (
    tester,
  ) async {
    final repo = FakeAi();
    repo.config['enabled'] = false;
    repo.config['available'] = false;
    await tester.pumpWidget(app(repo, screen));
    await tester.pumpAndSettle();
    expect(find.textContaining('家庭 AI 已关闭'), findsOneWidget);
    expect(find.textContaining('模型服务暂不可用'), findsOneWidget);
    expect(find.textContaining('可继续手工录题'), findsOneWidget);
    expect(repo.operations, isEmpty);
  });
  for (final mode in [
    'subject only',
    'details only',
    'both',
    'manual override',
  ]) {
    testWidgets(
      'classification subject choice reaches editor and save: $mode',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(800, 1800));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final repo = await _reviewable();
        final useDetails = mode == 'details only' || mode == 'both';
        final useSubject = mode != 'details only';
        repo.result = classified('english', .57);
        final drafts = <Map<String, dynamic>>[];
        final saves = <Map<String, dynamic>>[];
        await tester.pumpWidget(
          app(
            repo,
            ReviewQuestionEditor(
              familyId: 'family',
              childId: 'child',
              pinyin: false,
              initial: {
                'final_text': question['text'],
                'subject': question['subject'],
                'answers': ['15'],
                'knowledge_point': '已有知识点',
                'error_reason': '已有备注',
              },
              onDraftChanged: drafts.add,
              onSave: (data) async => saves.add(data),
            ),
          ),
        );
        await tap(tester, 'AI 分类建议（家长审核）');
        const choice = '已核对并采纳建议学科：英语';
        expect(
          tester
              .widget<CheckboxListTile>(
                find.widgetWithText(CheckboxListTile, choice),
              )
              .value,
          false,
        );
        expect(find.textContaining('学科置信度：57% · 低置信'), findsOneWidget);
        expect(
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, '采纳到当前草稿'),
              )
              .onPressed,
          isNull,
        );
        if (useSubject) await tap(tester, choice);
        if (useDetails) await tap(tester, '我已逐项核对建议，并确认候选错因适用于这道题');
        await tap(tester, '采纳到当前草稿');
        expect(repo.ends, 1);
        expect(repo.submits, 0);
        expect(saves, isEmpty);
        expect(drafts.last['subject'], useSubject ? 'english' : 'math');
        expect(
          tester
              .widget<DropdownButton<String>>(
                find.byType(DropdownButton<String>),
              )
              .value,
          drafts.last['subject'],
        );
        expect(drafts.last['knowledge_point'], useDetails ? '进位加法' : '已有知识点');
        expect(drafts.last['error_reason'], useDetails ? '计算过程待核对' : '已有备注');
        if (mode == 'manual override') {
          await tester.tap(find.byType(DropdownButton<String>));
          await tester.pumpAndSettle();
          await tap(tester, '语文');
        }
        await tap(tester, '保存');
        expect(
          saves.single['subject'],
          mode == 'manual override'
              ? 'chinese'
              : useSubject
              ? 'english'
              : 'math',
        );
        expect(saves.single['answers'], ['15']);
      },
    );
  }

  testWidgets(
    'classification subject choice can be abandoned or explicitly dismissed without editing the draft',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final repo = await _reviewable();
      repo.result = classified('english', .9);
      final changes = <Map<String, dynamic>>[];
      await tester.pumpWidget(
        app(
          repo,
          ReviewQuestionEditor(
            familyId: 'family',
            childId: 'child',
            pinyin: false,
            initial: {
              'final_text': question['text'],
              'subject': question['subject'],
            },
            onDraftChanged: changes.add,
          ),
        ),
      );
      await tap(tester, 'AI 分类建议（家长审核）');
      const choice = '已核对并采纳建议学科：英语';
      await tap(tester, choice);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(changes, isEmpty);
      expect(repo.ends, 0);
      await tap(tester, 'AI 分类建议（家长审核）');
      expect(
        tester
            .widget<CheckboxListTile>(
              find.widgetWithText(CheckboxListTile, choice),
            )
            .value,
        false,
      );
      await tap(tester, choice);
      await tap(tester, '结束并清除本次建议');
      await tap(tester, '确认结束');
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(repo.ends, 1);
      expect(repo.submits, 0);
      expect(changes, isEmpty);
      expect(
        tester
            .widget<DropdownButton<String>>(find.byType(DropdownButton<String>))
            .value,
        'math',
      );
    },
  );

  testWidgets(
    'classification subject confirmation resets if the inspected suggestion changes',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final repo = await _reviewable();
      repo.result = classified('chinese', .9);
      await tester.pumpWidget(app(repo, screen));
      await tester.pumpAndSettle();
      await tap(tester, '已核对并采纳建议学科：语文');
      repo.result = classified('english', .9);
      await tap(tester, '采纳到当前草稿');
      expect(repo.ends, 0);
      expect(repo.draft, isNotNull);
      expect(
        tester
            .widget<CheckboxListTile>(
              find.widgetWithText(CheckboxListTile, '已核对并采纳建议学科：英语'),
            )
            .value,
        false,
      );
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '采纳到当前草稿'))
            .onPressed,
        isNull,
      );
    },
  );

  testWidgets('classification omits absent or unusable subject suggestions', (
    tester,
  ) async {
    final repo = await _reviewable();
    await tester.pumpWidget(app(repo, screen));
    await tester.pumpAndSettle();
    expect(find.textContaining('采纳建议学科'), findsNothing);
    for (final subject in [
      null,
      'math',
      {'value': 'history', 'confidence': .9},
      {'value': 'math', 'confidence': 1.2},
      {'value': 'math', 'confidence': '0.9'},
    ]) {
      repo.result = {
        ...output(),
        'prompt_version': 'question-structure-v2',
        'structured_output': {
          ...output()['structured_output'] as Map,
          'subject': subject,
        },
      };
      await tap(tester, '核对原请求');
      expect(find.textContaining('采纳建议学科'), findsNothing);
      expect(find.text('建议知识点：进位加法'), findsOneWidget);
    }
  });
  testWidgets(
    'AI needs explicit consent, lost response only inspects original request, low confidence needs review',
    (tester) async {
      final repo = FakeAi()..loseReply = true;
      await tester.pumpWidget(app(repo, screen));
      await tester.pumpAndSettle();
      expect(repo.submits, 0);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '发送本次分析'))
            .onPressed,
        isNull,
      );
      await tap(tester, '我已去除隐私信息，同意发送这些文字进行本次分析');
      await tap(tester, '发送本次分析');
      expect(repo.submits, 1);
      expect(find.textContaining('未能确认结果'), findsOneWidget);
      await tap(tester, '核对原请求');
      expect(repo.submits, 1);
      expect(find.textContaining('低置信'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '采纳到当前草稿'))
            .onPressed,
        isNull,
      );
      expect(repo.operations, ['inspect', 'submit', 'inspect']);
      expect(repo.ends, 0);
    },
  );
  testWidgets(
    'AI restores frozen earlier input without resending and prevents applying it to another question',
    (tester) async {
      final repo = FakeAi();
      await repo.prepare('family', 'child', {'text': '旧题目', 'subject': 'math'});
      repo.status = 'completed';
      repo.result = output();
      await tester.pumpWidget(app(repo, screen));
      await tester.pumpAndSettle();
      expect(find.text('旧题目'), findsOneWidget);
      expect(find.textContaining('与当前编辑内容不同'), findsOneWidget);
      expect(repo.submits, 0);
      await tap(tester, '我已逐项核对建议，并确认候选错因适用于这道题');
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '采纳到当前草稿'))
            .onPressed,
        isNull,
      );
    },
  );
  testWidgets(
    'a concurrent classification draft cannot inherit consent for another question',
    (tester) async {
      final repo = FakeAi();
      await tester.pumpWidget(app(repo, screen));
      await tester.pumpAndSettle();
      await tap(tester, '我已去除隐私信息，同意发送这些文字进行本次分析');
      await repo.prepare('family', 'child', {
        'text': '另一道待确认的题目',
        'subject': 'math',
      });
      await tap(tester, '发送本次分析');
      expect(repo.submits, 0);
      expect(find.text('另一道待确认的题目'), findsOneWidget);
      await tap(tester, '核对原请求');
      expect(
        tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
        false,
      );
      expect(repo.submits, 0);
    },
  );
  testWidgets(
    'AI apply rechecks a remotely disabled result and never adopts stale suggestion',
    (tester) async {
      final repo = FakeAi();
      await repo.prepare('family', 'child', question);
      repo.status = 'completed';
      repo.result = output();
      await tester.pumpWidget(app(repo, screen));
      await tester.pumpAndSettle();
      await tap(tester, '我已逐项核对建议，并确认候选错因适用于这道题');
      repo.status = 'discarded';
      repo.result = null;
      await tap(tester, '采纳到当前草稿');
      expect(repo.ends, 0);
      expect(find.text('请求状态：结果已清除'), findsOneWidget);
      expect(find.text('采纳到当前草稿'), findsNothing);
    },
  );
  testWidgets(
    'AI flags suppress ordinary suggestions and parent expiry hides text and controls',
    (tester) async {
      final repo = FakeAi();
      await repo.prepare('family', 'child', question);
      repo.status = 'completed';
      repo.result = {
        ...classified('english', .95),
        'safety_flags': ['bullying'],
      };
      final container = ProviderContainer(overrides: _overrides(repo));
      addTearDown(container.dispose);
      await tester.pumpWidget(app(repo, screen, container: container));
      await tester.pumpAndSettle();
      expect(find.textContaining('可信任的成年人'), findsOneWidget);
      expect(find.text('采纳到当前草稿'), findsNothing);
      expect(find.textContaining('采纳建议学科'), findsNothing);
      container.read(parent.notifier).state = null;
      await tester.pumpAndSettle();
      expect(find.text(question['text']!), findsNothing);
      expect(find.textContaining('家长授权已到期'), findsOneWidget);
    },
  );
  testWidgets(
    'AI cancellation failure retains request and does not enable a second paid submission',
    (tester) async {
      final repo = FakeAi()..failEnd = true;
      await repo.prepare('family', 'child', question);
      repo.status = 'running';
      await tester.pumpWidget(app(repo, screen));
      await tester.pumpAndSettle();
      await tap(tester, '结束并清除本次建议');
      await tap(tester, '确认结束');
      expect(repo.draft, isNotNull);
      expect(repo.ends, 0);
      expect(find.text('发送本次分析'), findsNothing);
    },
  );
  testWidgets(
    'AI settings save explicit off and expose actual usage without optimistic success',
    (tester) async {
      final repo = FakeAi();
      await tester.pumpWidget(
        app(repo, const AiSettingsScreen(familyId: 'family')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('家长逐次核对、勾选同意并主动发送'), findsOneWidget);
      expect(find.textContaining('错题分析发送题目文字、学科和年级'), findsOneWidget);
      expect(find.textContaining('生成相似题还会发送知识点和目标难度'), findsOneWidget);
      expect(find.textContaining('AI 周报只发送报告中的日期和汇总数字'), findsOneWidget);
      expect(find.textContaining('统计时的待复习题数'), findsOneWidget);
      await tap(tester, '允许 AI 分析');
      expect(repo.config['enabled'], true);
      await tap(tester, '保存设置');
      expect(repo.config['enabled'], false);
      expect(find.text('AI 设置已保存'), findsOneWidget);
      expect(repo.submits, 0);
      expect(find.textContaining('这不是供应商实际账单'), findsOneWidget);
    },
  );
  testWidgets(
    'AI accepted suggestion returns only reviewed data after a fresh receipt',
    (tester) async {
      final repo = FakeAi();
      await repo.prepare('family', 'child', question);
      repo.status = 'completed';
      repo.result = output();
      Map<String, dynamic>? adopted;
      await tester.pumpWidget(
        app(
          repo,
          Builder(
            builder: (context) => Scaffold(
              body: FilledButton(
                onPressed: () async {
                  adopted = await Navigator.push<Map<String, dynamic>>(
                    context,
                    MaterialPageRoute(builder: (_) => screen),
                  );
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      );
      await tap(tester, '打开');
      await tap(tester, '我已逐项核对建议，并确认候选错因适用于这道题');
      await tap(tester, '采纳到当前草稿');
      expect(adopted!['input'], question);
      expect(
        (adopted!['result'] as Map)['structured_output'],
        output()['structured_output'],
      );
      expect(repo.ends, 1);
      expect(repo.operations, ['inspect', 'inspect']);
    },
  );

  testWidgets(
    'classification from the family overview reviews its target child even when home shows a sibling',
    (tester) async {
      final repo = await _reviewable();
      final container = ProviderContainer(overrides: _overrides(repo));
      addTearDown(container.dispose);
      container.read(selectedChildIdProvider.notifier).state = 'sibling';
      await tester.pumpWidget(app(repo, screen, container: container));
      await tester.pumpAndSettle();
      expect(find.text('建议知识点：进位加法'), findsOneWidget);
      expect(repo.operations, ['inspect']);
    },
  );

  for (final change in ['孩子', '家庭目录', '帐号', '退出登录', 'PIN 到期', '重新授权']) {
    testWidgets(
      'classification interrupted by $change keeps the original draft and ignores its late adoption check',
      (tester) async {
        final repo = await _reviewable();
        final container = ProviderContainer(overrides: _overrides(repo));
        addTearDown(container.dispose);
        await tester.pumpWidget(app(repo, screen, container: container));
        await tester.pumpAndSettle();
        expect(find.text('建议知识点：进位加法'), findsOneWidget);
        await tap(tester, '我已逐项核对建议，并确认候选错因适用于这道题');
        repo.inspectGate = Completer<void>();
        await startAction(tester, '采纳到当前草稿');
        expect(repo.operations, ['inspect', 'inspect']);
        final directory = container.read(_directory);
        final deadline = container.read(parentAuthorizedUntilProvider);
        switch (change) {
          case '孩子':
            container.read(selectedChildIdProvider.notifier).state = 'sibling';
          case '家庭目录':
            container.read(_directory.notifier).state = [];
          case '帐号':
            container.read(_account.notifier).state = 'other-parent';
          case '退出登录':
            container.read(signingOutProvider.notifier).state = true;
          case 'PIN 到期':
            container.read(parent.notifier).state = null;
          case '重新授权':
            container.read(parentAuthorizedUntilProvider.notifier).state =
                DateTime.utc(2026, 1, 3);
        }
        await tester.pump();
        expect(find.text(question['text']!), findsNothing);
        expect(find.text('建议知识点：进位加法'), findsNothing);
        expect(find.text('采纳到当前草稿'), findsNothing);
        container.read(selectedChildIdProvider.notifier).state = null;
        container.read(_directory.notifier).state = directory;
        container.read(_account.notifier).state = 'parent';
        container.read(signingOutProvider.notifier).state = false;
        container.read(parent.notifier).state = 'family';
        container.read(parentAuthorizedUntilProvider.notifier).state = deadline;
        repo.inspectGate!.complete();
        await tester.pumpAndSettle();
        expect(find.text(question['text']!), findsNothing);
        expect(repo.ends, 0);
        expect(repo.draft, isNotNull);
        expect(repo.submits, 0);
      },
    );
  }

  testWidgets(
    'classification checks the actual PIN deadline before starting a paid request',
    (tester) async {
      final repo = _GatedAi();
      final container = ProviderContainer(overrides: _overrides(repo));
      addTearDown(container.dispose);
      await tester.pumpWidget(app(repo, screen, container: container));
      await tester.pumpAndSettle();
      await tap(tester, '我已去除隐私信息，同意发送这些文字进行本次分析');
      repo.inspectGate = Completer<void>();
      await startAction(tester, '发送本次分析');
      expect(repo.operations, ['inspect']);
      // The server-anchored clock can cross the deadline before the UI timer runs.
      container.read(_clock.notifier).state = container.read(
        parentAuthorizedUntilProvider,
      )!;
      repo.inspectGate!.complete();
      await tester.pumpAndSettle();
      expect(repo.submits, 0);
      expect(repo.ends, 0);
      expect(repo.draft, isNotNull);
      expect(find.text(question['text']!), findsNothing);
    },
  );

  testWidgets(
    'a server denial during classification adoption hides the earlier private suggestion',
    (tester) async {
      final repo = await _reviewable();
      await tester.pumpWidget(app(repo, screen));
      await tester.pumpAndSettle();
      await tap(tester, '我已逐项核对建议，并确认候选错因适用于这道题');
      repo.inspectError = const PostgrestException(
        message: 'Access denied',
        code: '42501',
      );
      await tap(tester, '采纳到当前草稿');
      expect(find.text(question['text']!), findsNothing);
      expect(find.text('建议知识点：进位加法'), findsNothing);
      expect(find.text('采纳到当前草稿'), findsNothing);
      expect(repo.ends, 0);
    },
  );

  for (final stage in ['inspect', 'dismiss']) {
    testWidgets(
      'back during classification adoption ($stage) leaves the editor open',
      (tester) async {
        final repo = await _reviewable();
        Object? adopted;
        await tester.pumpWidget(
          app(
            repo,
            Builder(
              builder: (context) => Scaffold(
                body: FilledButton(
                  onPressed: () async {
                    adopted = await Navigator.push<Map<String, dynamic>>(
                      context,
                      MaterialPageRoute(builder: (_) => screen),
                    );
                  },
                  child: const Text('返回的编辑页'),
                ),
              ),
            ),
          ),
        );
        await tap(tester, '返回的编辑页');
        await tap(tester, '我已逐项核对建议，并确认候选错因适用于这道题');
        final gate = Completer<void>();
        if (stage == 'inspect') {
          repo.inspectGate = gate;
        } else {
          repo.dismissGate = gate;
        }
        await startAction(tester, '采纳到当前草稿');
        // A cancellation already accepted by the server can still return after back.
        expect(repo.ends, stage == 'inspect' ? 0 : 1);
        await tester.pageBack();
        gate.complete();
        await tester.pumpAndSettle();
        expect(find.text('返回的编辑页'), findsOneWidget);
        expect(adopted, isNull);
        expect(repo.ends, stage == 'inspect' ? 0 : 1);
        expect(repo.draft, stage == 'inspect' ? isNotNull : isNull);
      },
    );
  }

  group('AI durable transport', () {
    late OfflineStore store;
    late SupabaseClient client;
    late SupabaseAiRepository repo;
    const uid = '10000000-0000-0000-0000-000000000001';
    final sent = <Map<String, dynamic>>[];
    String status = 'unknown';
    bool mismatch = false, loseSubmit = false;
    (int, Object)? edgeError;
    Completer<void>? hold;
    setUp(() async {
      store = OfflineStore(NativeDatabase.memory());
      sent.clear();
      status = 'unknown';
      edgeError = null;
      mismatch = false;
      loseSubmit = false;
      hold = null;
      client = SupabaseClient(
        'https://project.supabase.co',
        'public',
        httpClient: MockClient((request) async {
          http.Response reply(Object? body, [int code = 200]) => http.Response(
            jsonEncode(body),
            code,
            headers: {'content-type': 'application/json'},
            request: request,
          );
          if (request.url.path.endsWith('/token')) {
            return reply({
              'access_token':
                  'header.${base64UrlEncode(utf8.encode(jsonEncode({'sub': uid, 'exp': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600})))}.signature',
              'refresh_token': 'refresh',
              'token_type': 'bearer',
              'expires_in': 3600,
              'user': {
                'id': uid,
                'aud': 'authenticated',
                'role': 'authenticated',
                'email': 'parent@example.test',
                'app_metadata': {},
                'user_metadata': {},
                'created_at': '2026-11-04T00:00:00Z',
              },
            });
          }
          if (request.url.path.endsWith('/logout')) return reply({});
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          sent.add(body);
          await hold?.future;
          if (request.url.path.endsWith('/ai-analysis')) {
            if (edgeError case (final code, final details)) {
              return reply(details, code);
            }
            status = 'running';
            if (loseSubmit) {
              loseSubmit = false;
              return reply({'error': 'unknown'}, 503);
            }
          }
          if (body['operation'] == 'cancel') status = 'discarded';
          return reply({
            'request_id': mismatch ? 'wrong' : body['request_id'],
            'child_id': body['child_id'] ?? body['target_child_id'],
            'status': status,
          });
        }),
      );
      await client.auth.signInWithPassword(
        email: 'parent@example.test',
        password: 'local-test-only',
      );
      repo = SupabaseAiRepository(client, store);
    });
    tearDown(() async {
      await client.dispose();
      await store.close();
    });
    test(
      'SDK decodes exact pre-dispatch errors and preserves uncertain receipts',
      () async {
        final draft = await repo.prepare('family', 'child', question);
        final request = draft['request_id'] as String;
        for (final (code, details, message) in [
          (403, {'error': 'AI_LIMIT_REACHED'}, '剩余预算不足'),
          (403, {'error': 'AI_SOURCE_CHANGED'}, '原题已更新'),
          (403, {'error': 'AI_REPORT_CHANGED'}, '本周统计已更新'),
          (503, {'error': 'AI_UNAVAILABLE'}, '模型服务暂不可用'),
          (503, {'error': 'AI_INSPECT_ORIGINAL_REQUEST'}, null),
          (503, {'error': 'AI_LIMIT_REACHED'}, null),
          (403, {'error': 'OTHER_AI_LIMIT_REACHED'}, null),
          (403, 'AI_LIMIT_REACHED', null),
          (401, {'error': 'AI_DISABLED'}, null),
        ]) {
          edgeError = (code, details);
          await expectLater(
            repo.resolve('child', request, 'submit'),
            throwsA(
              isA<FunctionException>().having(
                aiSubmissionDenialMessage,
                'specific notice',
                message == null ? isNull : contains(message),
              ),
            ),
          );
          expect(await repo.pending('child'), draft);
        }
        expect(sent.every((body) => body['request_id'] == request), isTrue);
        expect(sent, hasLength(9));
      },
    );
    test(
      'request is stored before sending and resumed after unknown acknowledgement with identical immutable input',
      () async {
        final input = Map<String, dynamic>.from(question);
        final first = await repo.prepare('family', 'child', input);
        input['text'] = 'changed';
        expect(first['input'], question);
        loseSubmit = true;
        await expectLater(
          repo.resolve('child', first['request_id'] as String, 'submit'),
          throwsA(isA<FunctionException>()),
        );
        repo = SupabaseAiRepository(client, store);
        final saved = await repo.pending('child');
        expect(saved, first);
        final result = await repo.resolve(
          'child',
          first['request_id'] as String,
          'inspect',
        );
        expect(result['status'], 'running');
        expect(sent[0]['input'], sent[1]['input']);
        expect(sent[0]['request_id'], sent[1]['request_id']);
        expect(
          await repo.prepare('family', 'child', {
            'text': 'other',
            'subject': 'math',
          }),
          first,
        );
        await repo.dismiss('child', first['request_id'] as String);
        expect(await repo.pending('child'), isNull);
        expect(sent.last['operation'], 'cancel');
      },
    );
    test(
      'receipt mismatch retains pending request and child deletion removes text and rejects a late response',
      () async {
        final draft = await repo.prepare('family', 'child', question);
        mismatch = true;
        await expectLater(
          repo.resolve('child', draft['request_id'] as String, 'inspect'),
          throwsStateError,
        );
        expect(await repo.pending('child'), isNotNull);
        mismatch = false;
        hold = Completer<void>();
        final response = repo.resolve(
          'child',
          draft['request_id'] as String,
          'inspect',
        );
        final expectation = expectLater(response, throwsStateError);
        while (sent.length < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        await store.removeChildData('child');
        hold!.complete();
        await expectation;
        expect(await store.read(uid, 'ai-request:child'), isNull);
      },
    );
    test(
      'cancellation receipt mismatch preserves intent; targeted question cleanup erases only that child AI draft',
      () async {
        final a = await repo.prepare(
          'family',
          'child',
          question,
          generation: 3,
        );
        await repo.prepare('family', 'sibling', question);
        mismatch = true;
        await expectLater(
          repo.dismiss('child', a['request_id'] as String),
          throwsStateError,
        );
        expect(await repo.pending('child'), isNotNull);
        expect(sent.last['expected_generation'], 3);
        await store.removeReviewCache(
          uid,
          childId: 'child',
          questionIds: {'question'},
        );
        expect(await repo.pending('child'), isNull);
        expect(await repo.pending('sibling'), isNotNull);
      },
    );
    test(
      'logout during response rejects private output without writing it to local storage',
      () async {
        final draft = await repo.prepare('family', 'child', question);
        hold = Completer<void>();
        final response = repo.resolve(
          'child',
          draft['request_id'] as String,
          'inspect',
        );
        final expectation = expectLater(response, throwsStateError);
        while (sent.isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        await client.auth.signOut();
        hold!.complete();
        await expectation;
        expect(
          (await store.read(uid, 'ai-request:child'))!.containsKey('result'),
          false,
        );
      },
    );
  });
}
