import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/wrong_questions/data/question_catalog.dart';
import 'package:learning_planet/features/wrong_questions/data/review_repository.dart';
import 'package:learning_planet/features/worksheets/data/worksheet_repository.dart';
import 'package:learning_planet/features/worksheets/data/worksheet_question_titles.dart';
import 'package:learning_planet/features/worksheets/presentation/worksheet_screen.dart';
import 'ai_analysis_test.dart' show analysisEntryOverrides;
import 'support/worksheet_catalog.dart';
import 'worksheet_test.dart' show FakeWorksheet;

class _FlakyCatalog extends WorksheetTestCatalog {
  _FlakyCatalog(super.rows) : super(pageSize: 1);
  var moreAttempts = 0;
  @override
  Future<QuestionCatalogPage> page(
    QuestionCatalogScope scope, [
    Map<String, dynamic>? cursor,
  ]) async {
    if (cursor != null && ++moreAttempts == 1) {
      throw const SocketException('offline');
    }
    return super.page(scope, cursor);
  }
}

Map<String, dynamic> _row(
  String id, {
  String kind = 'question',
  String subject = 'math',
  String mastery = 'review_due',
  bool archived = false,
}) => {
  'id': id,
  'child_id': 'child',
  'review_kind': kind,
  'subject': subject,
  'mastery_status': mastery,
  'archived': archived,
  'final_text': '练习$id',
};

Future<void> _mount(
  WidgetTester tester,
  WorksheetTestCatalog catalog,
  FakeWorksheet jobs, {
  Widget screen = const WorksheetScreen(childId: 'child', familyId: 'family'),
  Future<Map<String, String>> Function(List<String>)? titles,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        ...analysisEntryOverrides(),
        activeParentFamilyProvider.overrideWithValue('family'),
        worksheetRepositoryProvider.overrideWithValue(jobs),
        questionCatalogRepositoryProvider.overrideWithValue(catalog),
        worksheetQuestionTitlesProvider.overrideWith(
          (_, selection) async => titles == null
              ? {for (final id in selection.ids) id: '预选$id'}
              : await titles(selection.ids),
        ),
        // Reading all questions is independent of the first catalog page and may never finish.
        reviewQuestionsProvider(
          'child',
        ).overrideWith((ref) => Completer<List<Map<String, dynamic>>>().future),
      ],
      child: MaterialApp(home: screen),
    ),
  );
  await tester.pump();
}

Finder _key(String value) => find.byKey(ValueKey(value));
Future<void> _show(WidgetTester tester, Finder target) async {
  final scroll = find
      .byWidgetPredicate(
        (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
      )
      .first;
  if (target.evaluate().isEmpty) {
    tester.state<ScrollableState>(scroll).position.jumpTo(0);
    await tester.pump();
    await tester.scrollUntilVisible(
      target,
      300,
      scrollable: scroll,
      maxScrolls: 100,
    );
  }
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await _show(tester, target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _choose(WidgetTester tester, String label, String text) async {
  await _tap(tester, _key('worksheet-filter-$label'));
  await tester.tap(find.text(text).last);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'worksheet opens both first pages without waiting for the whole question bank',
    (tester) async {
      final catalog = WorksheetTestCatalog([
        for (var i = 0; i < 1250; i++) _row('q$i'),
        _row('p', kind: 'pinyin', subject: 'chinese'),
      ]);
      await _mount(tester, catalog, FakeWorksheet());
      expect(
        catalog.requests.map((entry) => entry.scope.kind),
        unorderedEquals(['question', 'pinyin']),
      );
      expect(catalog.requests.every((entry) => entry.offset == 0), isTrue);
      expect(find.text('试卷标题'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'worksheet keeps catalog filters and mixed selection order across pages, searches and bulk picking',
    (tester) async {
      final catalog = WorksheetTestCatalog([
        _row('q1'),
        _row('q2'),
        _row('q3'),
        _row('p', kind: 'pinyin', subject: 'chinese'),
        _row('archived', archived: true),
        _row('mastered', mastery: 'mastered'),
        _row('en', subject: 'english'),
      ], pageSize: 2);
      final repo = FakeWorksheet();
      final scope = questionCatalogScope(
        child: 'child',
        family: 'family',
        subject: 'math',
        mastery: 'review_due',
        archive: 'active',
        keyword: '练习',
      );
      final lookedUp = <List<String>>[];
      await _mount(
        tester,
        catalog,
        repo,
        screen: WorksheetScreen(
          childId: 'child',
          familyId: 'family',
          initialScope: scope,
          initialQuestionIds: const ['outside'],
        ),
        titles: (ids) async {
          lookedUp.add(ids);
          return {'outside': '另一页上预选的词语'};
        },
      );
      expect(catalog.requests.single.scope, scope);
      expect(find.text('当前筛选：错题 · 数学 · 待复习 · 未归档 · 关键词“练习”'), findsOneWidget);
      await _tap(tester, _key('worksheet-select-loaded'));
      await _tap(tester, _key('worksheet-more-question'));
      await _tap(tester, _key('worksheet-select-loaded'));
      expect(catalog.requests.map((request) => request.offset), [0, 2]);
      await _choose(tester, '题目类型', '拼音词库');
      await _choose(tester, '学科', '全部学科');
      await _tap(tester, _key('worksheet-pick-p'));
      final search = _key('worksheet-search');
      await _show(tester, search);
      await tester.enterText(search, '没有这道题');
      await tester.pump(const Duration(milliseconds: 301));
      await tester.pumpAndSettle();
      expect(catalog.requests.last.scope.keyword, '没有这道题');
      final total = find.textContaining('/100 · 可拖动排序');
      await _show(tester, total);
      expect(tester.widget<Text>(total).data, '已选 5/100 · 可拖动排序');
      await _show(tester, find.text('1. 另一页上预选的词语'));
      expect(lookedUp, [
        ['outside'],
      ]);
      final reorder = tester.widget<ReorderableListView>(
        find.byType(ReorderableListView),
      );
      // ignore: deprecated_member_use
      reorder.onReorder!(4, 0);
      await tester.pumpAndSettle();
      await tester.tap(find.text('生成服务端 PDF'));
      await tester.pumpAndSettle();
      expect(repo.creates.single['ids'], ['p', 'outside', 'q1', 'q2', 'q3']);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'bulk selection stops at one hundred and keeps prior order when initial labels fail',
    (tester) async {
      final catalog = WorksheetTestCatalog([_row('a'), _row('b')]);
      final initial = List.generate(99, (index) => 'old$index');
      final jobs = FakeWorksheet();
      await _mount(
        tester,
        catalog,
        jobs,
        screen: WorksheetScreen(
          childId: 'child',
          familyId: 'family',
          initialQuestionIds: initial,
        ),
        titles: (_) async => throw StateError('暂时离线'),
      );
      await _tap(tester, _key('worksheet-select-loaded'));
      expect(find.textContaining('已选满 100 题'), findsOneWidget);
      expect(
        tester
            .widget<OutlinedButton>(_key('worksheet-select-loaded'))
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('生成服务端 PDF'));
      await tester.pumpAndSettle();
      expect(jobs.creates.single['ids'], [...initial, 'a']);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'paging after a disconnect keeps the selected first row and retries its continuation',
    (tester) async {
      final jobs = FakeWorksheet();
      final catalog = _FlakyCatalog([_row('a'), _row('b')]);
      await _mount(
        tester,
        catalog,
        jobs,
        screen: WorksheetScreen(
          childId: 'child',
          familyId: 'family',
          initialScope: questionCatalogScope(child: 'child', family: 'family'),
        ),
      );
      await _tap(tester, _key('worksheet-pick-a'));
      await _tap(tester, _key('worksheet-more-question'));
      expect(find.text('重试加载更多错题'), findsOneWidget);
      expect(
        tester.widget<CheckboxListTile>(_key('worksheet-pick-a')).value,
        isTrue,
      );
      await _tap(tester, _key('worksheet-more-question'));
      expect(catalog.moreAttempts, 2);
      await _tap(tester, _key('worksheet-pick-b'));
      await tester.tap(find.text('生成服务端 PDF'));
      await tester.pumpAndSettle();
      expect(jobs.creates.single['ids'], ['a', 'b']);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
