import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:learning_planet/features/auth_family/application/auth_providers.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/auth_family/domain/family.dart'
    as domain;
import 'package:learning_planet/features/reports/data/report_repository.dart';
import 'package:learning_planet/features/reports/domain/learning_report.dart';
import 'package:learning_planet/features/reports/presentation/learning_report_screen.dart';

LearningReport sample({String end = '2026-11-04', bool empty = false}) =>
    LearningReport({
      'start_date': end,
      'end_date': end,
      'today': '2026-11-04',
      'timezone': 'Asia/Shanghai',
      'tasks': {
        'expected': empty ? 0 : 2,
        'completed': empty ? 0 : 1,
        'effective_seconds': 720,
        'completion_rate': empty ? null : 0.5,
      },
      'reviews': {'answered': 0, 'correct': 0, 'accuracy': null},
      'coins': {'income': 25, 'spent': 0, 'adjustment_out': 0, 'xp': 20},
      'days': [
        {'day': end, 'expected': empty ? 0 : 2, 'completed': empty ? 0 : 1},
      ],
      'activities': <Map<String, dynamic>>[],
      'activity_count': 0,
      'due_now': 0,
    });

class FakeReports implements ReportRepository {
  FakeReports({this.familyToday = '2026-11-04'});
  final String familyToday;
  final calls = <ReportScope>[];
  bool fail = false;
  Completer<LearningReport>? pending;
  Map<String, dynamic>? mastery;
  @override
  Future<LearningReport> load(ReportScope scope) async {
    calls.add(scope);
    if (fail) throw StateError('network');
    if (pending != null) return pending!.future;
    final end = scope.endDate ?? familyToday;
    final report = sample(end: end);
    return LearningReport({
      ...report.data,
      'today': familyToday,
      'period': scope.period,
      if (scope.period == 'week')
        'start_date': DateTime.parse(
          '${end}T00:00:00Z',
        ).subtract(const Duration(days: 6)).toIso8601String().substring(0, 10),
      if (mastery != null) 'mastery': mastery,
    });
  }
}

void main() {
  final owner = StateProvider((ref) => 'parent');
  test(
    'legacy reports remain readable and invalid mastery counts are rejected',
    () {
      final original = sample();
      expect(original.mastery, isNull);
      final current = {
        'total': 1,
        'unmastered': 0,
        'practicing': 0,
        'review_due': 0,
        'mastered': 1,
      };
      final row = {
        'version': 'mastery-v1',
        'as_of_date': original.today,
        'current': current,
        'period': {'mastered_questions': 3},
      };
      for (final invalid in [
        {...row, 'as_of_date': '2026-11-03'},
        {...row, 'version': 'unknown'},
        {...row, 'current': null},
        {
          ...row,
          'current': {...current, 'total': 2},
        },
        {
          ...row,
          'period': {'mastered_questions': -1},
        },
      ]) {
        expect(
          () => LearningReport({...original.data, 'mastery': invalid}),
          throwsFormatException,
        );
      }
    },
  );

  test(
    'empty report uses no-data rates and an actionable evidence-based suggestion',
    () {
      expect(reportPercent(null), '暂无数据');
      expect(reportPercent(0), '0%');
      expect(reportDuration(65), '1 分 5 秒');
      expect(sample(empty: true).suggestion.basis, contains('没有已生成'));
      expect(sample().suggestion.basis, contains('2 项任务'));
      final due = sample().data..['due_now'] = 3;
      expect(LearningReport(due).suggestion.basis, contains('3 道'));
    },
  );

  Future<ProviderContainer> mount(
    WidgetTester tester,
    FakeReports repository, {
    bool parent = true,
    double scale = 1,
    Widget home = const LearningReportScreen(
      childId: 'child',
      familyId: 'family',
      childNickname: '小星',
    ),
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          reportRepositoryProvider.overrideWithValue(repository),
          authAccountIdProvider.overrideWith((ref) => ref.watch(owner)),
          familiesProvider.overrideWith(
            (ref) => const [
              domain.Family(
                id: 'family',
                name: '家庭',
                timezone: 'Asia/Shanghai',
                children: [
                  domain.ChildProfile(
                    id: 'child',
                    familyId: 'family',
                    nickname: '小星',
                    grade: 2,
                  ),
                  domain.ChildProfile(
                    id: 'sibling',
                    familyId: 'family',
                    nickname: '小月',
                    grade: 2,
                  ),
                ],
              ),
            ],
          ),
          parentModeProvider.overrideWith((ref) => parent),
          parentFamilyIdProvider.overrideWith((ref) => 'family'),
          parentAuthorizedUntilProvider.overrideWith(
            (ref) => DateTime.now().add(const Duration(hours: 1)),
          ),
        ],
        child: MaterialApp(
          theme: ThemeData(splashFactory: InkRipple.splashFactory),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: home,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    return ProviderScope.containerOf(
      tester.element(find.byType(LearningReportScreen)),
    );
  }

  testWidgets('child mode does not load reports', (tester) async {
    final repository = FakeReports();
    await mount(tester, repository, parent: false);
    expect(repository.calls, isEmpty);
    expect(find.textContaining('重新验证 PIN'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'historical report distinguishes period mastery from today’s question bank',
    (tester) async {
      final repository = FakeReports()
        ..mastery = {
          'version': 'mastery-v1',
          'as_of_date': '2026-11-04',
          'current': {
            'total': 8,
            'unmastered': 2,
            'practicing': 1,
            'review_due': 2,
            'mastered': 3,
          },
          'period': {'mastered_questions': 1},
        };
      await mount(tester, repository);
      await tester.tap(find.text('前一天'));
      await tester.pumpAndSettle();
      expect(repository.calls.last.endDate, '2026-11-03');
      await tester.scrollUntilVisible(find.text('错题掌握'), 260);
      expect(find.text('本期记录到 1 道错题通过第 30 天复测'), findsOneWidget);
      expect(find.text('截至 2026-11-04，题库中有 8 道错题'), findsOneWidget);
      expect(find.textContaining('已掌握 3 道'), findsOneWidget);
      expect(find.textContaining('练习中 1 道'), findsOneWidget);
      expect(find.textContaining('待复习 2 道'), findsOneWidget);
      expect(find.textContaining('未掌握 2 道'), findsOneWidget);
    },
  );

  testWidgets(
    'an empty active bank can have a recorded mastery in the period',
    (tester) async {
      final repository = FakeReports()
        ..mastery = {
          'version': 'mastery-v1',
          'as_of_date': '2026-11-04',
          'current': {
            'total': 0,
            'unmastered': 0,
            'practicing': 0,
            'review_due': 0,
            'mastered': 0,
          },
          'period': {'mastered_questions': 2},
        };
      await mount(tester, repository, scale: 2);
      await tester.scrollUntilVisible(find.text('错题掌握'), 250);
      expect(find.text('本期记录到 2 道错题通过第 30 天复测'), findsOneWidget);
      expect(find.text('截至 2026-11-04，题库中有 0 道错题'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'day/week navigation uses server date and supports historical periods',
    (tester) async {
      final repository = FakeReports();
      await mount(tester, repository);
      expect(find.textContaining('完成 1 / 2 项'), findsOneWidget);
      expect(repository.calls.single.endDate, isNull);
      await tester.tap(find.text('前一天'));
      await tester.pumpAndSettle();
      expect(repository.calls.last.endDate, '2026-11-03');
      await tester.tap(find.text('周报 · 近7天'));
      await tester.pumpAndSettle();
      expect(repository.calls.last.period, 'week');
      expect(repository.calls.last.endDate, isNull);
      await tester.tap(find.text('前7天'));
      await tester.pumpAndSettle();
      expect(repository.calls.last.endDate, '2026-10-28');
      await tester.tap(find.text('回到今天'));
      await tester.pumpAndSettle();
      expect(repository.calls.last.endDate, isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'authorization loss hides data and a late response cannot restore it',
    (tester) async {
      final repository = FakeReports()..pending = Completer();
      final container = await mount(tester, repository);
      container.read(parentModeProvider.notifier).state = false;
      await tester.pump();
      repository.pending!.complete(sample());
      await tester.pumpAndSettle();
      expect(find.textContaining('重新验证 PIN'), findsOneWidget);
      expect(find.textContaining('完成 1 / 2 项'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'late weekly check-in uses the chosen family date and keeps history navigation',
    (tester) async {
      final repo = FakeReports(familyToday: '2026-12-09');
      await mount(tester, repo);
      expect(find.text('选择周报截止日'), findsNothing);
      await tester.tap(find.text('周报 · 近7天'));
      await tester.pumpAndSettle();
      Future<DatePickerDialog> open() async {
        await tester.tap(find.text('选择周报截止日'));
        await tester.pumpAndSettle();
        return tester.widget<DatePickerDialog>(find.byType(DatePickerDialog));
      }

      final picker = await open();
      final dialog = tester.element(find.byType(DatePickerDialog));
      final localizations = MaterialLocalizations.of(dialog);
      expect(Localizations.localeOf(dialog).languageCode, 'zh');
      expect(Localizations.localeOf(dialog).scriptCode, 'Hans');
      expect(
        localizations.formatMonthYear(DateTime(2026, 12)),
        contains('12月'),
      );
      expect(localizations.narrowWeekdays, contains('一'));
      expect(
        localizations.parseCompactDate('2026/12/8'),
        DateTime(2026, 12, 8),
      );
      expect(picker.currentDate, DateTime(2026, 12, 9));
      expect(picker.initialDate, picker.currentDate);
      expect(picker.lastDate, picker.currentDate);
      expect(picker.firstDate, DateTime(2000));
      await tester.tap(find.text('8'));
      await tester.tap(find.text('查看周报'));
      await tester.pumpAndSettle();
      expect(repo.calls.last.endDate, '2026-12-08');
      expect(find.text('2026-12-02 至 2026-12-08'), findsOneWidget);
      final calls = repo.calls.length;
      expect((await open()).initialDate, DateTime(2026, 12, 8));
      await tester.tap(find.text('7'));
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(repo.calls.length, calls);
      expect(find.text('2026-12-02 至 2026-12-08'), findsOneWidget);
      await tester.tap(find.text('前7天'));
      await tester.pumpAndSettle();
      expect(repo.calls.last.endDate, '2026-12-01');
      await tester.tap(find.text('回到今天'));
      await tester.pumpAndSettle();
      expect(repo.calls.last.endDate, isNull);
      expect(find.text('2026-12-03 至 2026-12-09'), findsOneWidget);
      await tester.tap(find.text('月报'));
      await tester.pumpAndSettle();
      expect(find.text('选择周报截止日'), findsNothing);
    },
  );

  for (final change in ['PIN', 'owner', 'child', 'scope']) {
    testWidgets('weekly calendar discards selection after $change changes', (
      tester,
    ) async {
      final repo = FakeReports(familyToday: '2026-12-09');
      final period = ValueNotifier('week');
      addTearDown(period.dispose);
      final container = await mount(
        tester,
        repo,
        home: ValueListenableBuilder<String>(
          valueListenable: period,
          builder: (_, p, _) => LearningReportScreen(
            childId: 'child',
            familyId: 'family',
            childNickname: '小星',
            initialPeriod: p,
          ),
        ),
      );
      await tester.tap(find.text('选择周报截止日'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('8'));
      switch (change) {
        case 'PIN':
          container.read(parentAuthorizedUntilProvider.notifier).state =
              DateTime(2000);
        case 'owner':
          container.read(owner.notifier).state = 'other';
        case 'child':
          container.read(selectedChildIdProvider.notifier).state = 'sibling';
        case 'scope':
          period.value = 'day';
      }
      await tester.pump();
      await tester.tap(find.text('查看周报'));
      await tester.pumpAndSettle();
      expect(repo.calls.where((s) => s.endDate == '2026-12-08'), isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('network error can retry without showing fabricated totals', (
    tester,
  ) async {
    final repository = FakeReports()..fail = true;
    await mount(tester, repository);
    expect(find.textContaining('报告读取失败'), findsOneWidget);
    expect(find.textContaining('完成 1 / 2 项'), findsNothing);
    repository.fail = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.textContaining('完成 1 / 2 项'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('small screen and large text keep report sections readable', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await mount(tester, FakeReports(), scale: 2);
    expect(tester.takeException(), isNull);
    await tester.scrollUntilVisible(
      find.text('可以试试'),
      400,
      scrollable: find.byType(Scrollable).last,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
