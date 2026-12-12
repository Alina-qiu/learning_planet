import 'dart:async';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/auth_family/application/auth_providers.dart';
import 'package:learning_planet/features/worksheets/data/worksheet_question_titles.dart';
import 'support/worksheet_catalog.dart';
import 'package:learning_planet/features/worksheets/data/worksheet_repository.dart';
import 'package:learning_planet/features/worksheets/presentation/worksheet_screen.dart';
import 'package:learning_planet/features/worksheets/presentation/worksheet_pdf_screen.dart';
import 'support/mock_supabase.dart';
import 'ai_analysis_test.dart' show analysisEntryOverrides;

class FakeWorksheet implements WorksheetRepository {
  final bytes = Uint8List.fromList('%PDF-test-byte-identity'.codeUnits);
  final creates = <Map<String, dynamic>>[];
  bool fail = false, ready = false, changed = false;
  bool expired = false, historyOffline = false;
  Completer<Uint8List>? waitingForPdf;
  final downloadedChildren = <String>[];
  String expiresAt = '2099-01-01T00:00:00Z';
  String? generated;
  final deletes = <String>[];
  bool deleting = false;
  @override
  Future<WorksheetCleanupResult> cleanup(
    String child,
    String id, {
    String? requestId,
    void Function()? checkAccess,
  }) async {
    checkAccess?.call();
    deletes.add('$id:$requestId');
    if (fail) throw StateError('delete acknowledgement lost');
    return WorksheetCleanupResult.queued;
  }

  @override
  Future<void> create(
    String child,
    List<String> ids,
    Map<String, dynamic> config,
    String key,
  ) async {
    creates.add({
      'child': child,
      'ids': List.of(ids),
      'config': Map.of(config),
      'key': key,
    });
    if (fail) throw StateError('response lost');
  }

  @override
  Future<void> generate(String id) async => generated = id;
  @override
  Future<List<Map<String, dynamic>>> history(String child) async {
    if (historyOffline) throw StateError('未连接网络');
    return [
      if (ready)
        {
          'id': 'job',
          'config': {'title': '已生成卷'},
          'status': deleting ? 'deleting' : 'ready',
          'progress': 100,
          'pages': 2,
          'expires_at': expiresAt,
          'is_expired': expired,
        },
    ];
  }

  @override
  Future<Uint8List> download(String id, String child) async {
    downloadedChildren.add(child);
    if (waitingForPdf case final pending?) return pending.future;
    return changed ? Uint8List.fromList('%PDF-changed'.codeUnits) : bytes;
  }
}

class CancellableOutput extends FakeOutput {
  final started = Completer<String>();
  final done = Completer<bool>();
  String? cancelled;
  @override
  Future<bool> run(
    WorksheetExportAction action,
    Uint8List bytes,
    String filename,
    String request, {
    Duration? remaining,
  }) {
    exports.add(action.name);
    started.complete(request);
    return done.future;
  }

  @override
  Future<void> cancel(String request) async {
    cancelled = request;
    done.complete(false);
  }
}

class FakeOutput implements WorksheetOutput {
  final exports = <String>[];
  final inputs = <Uint8List>[];
  @override
  Future<bool> run(
    WorksheetExportAction action,
    Uint8List bytes,
    String filename,
    String request, {
    Duration? remaining,
  }) async {
    exports.add(action.name);
    inputs.add(bytes);
    return true;
  }

  @override
  Future<void> cancel(String request) async {}
}

class SlowWorksheetHistory extends FakeWorksheet {
  int requests = 0;

  @override
  Future<List<Map<String, dynamic>>> history(String child) async {
    requests++;
    final jobs = await super.history(child);
    if (requests == 1) {
      return [
        {...jobs.single, 'status': 'running', 'progress': 15, 'pages': null},
      ];
    }
    await Future<void>.delayed(const Duration(seconds: 7));
    return jobs;
  }
}

void main() {
  Future<void> mount(
    WidgetTester tester,
    FakeWorksheet repo, {
    bool parent = true,
    Widget? screen,
    FakeOutput? output,
    DateTime Function()? now,
  }) async {
    const rows = [
      {
        'id': 'q1',
        'final_text': '数学题',
        'subject': 'math',
        'review_kind': 'question',
      },
      {
        'id': 'q2',
        'final_text': '银行',
        'subject': 'chinese',
        'review_kind': 'pinyin',
      },
    ];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...analysisEntryOverrides(now: now),
          activeParentFamilyProvider.overrideWithValue(
            parent ? 'family' : null,
          ),
          worksheetRepositoryProvider.overrideWithValue(repo),
          worksheetOutputProvider.overrideWithValue(output ?? FakeOutput()),
          worksheetPreviewBuilderProvider.overrideWithValue(
            (bytes) => const Center(child: Text('原始字节预览')),
          ),
          worksheetCatalogOverride(rows),
          worksheetQuestionTitlesProvider.overrideWith(
            (_, selection) async => {
              for (final row in rows)
                if (selection.ids.contains(row['id']))
                  row['id']!: row['final_text']!,
            },
          ),
        ],
        child: MaterialApp(
          theme: ThemeData(splashFactory: InkRipple.splashFactory),
          home:
              screen ??
              const WorksheetScreen(
                childId: 'child',
                familyId: 'family',
                initialQuestionIds: ['q1', 'q2'],
              ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'slow worksheet updates reach a ready preview across polling intervals',
    (tester) async {
      final repo = SlowWorksheetHistory()..ready = true;
      await mount(tester, repo);
      await tester.tap(find.text('生成历史'));
      await tester.pumpAndSettle();
      expect(find.textContaining('正在生成 · 15%'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(repo.requests, 2);
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      await tester.tap(find.byTooltip('刷新生成历史'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(find.text('预览 / 导出'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(repo.requests, 2);
      await tester.tap(find.text('预览 / 导出'));
      await tester.pumpAndSettle();
      expect(find.text('原始字节预览'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'history actions follow server retention even with a skewed device clock',
    (tester) async {
      final repo = FakeWorksheet()
        ..ready = true
        ..expiresAt = '2000-01-01T00:00:00Z';
      await mount(tester, repo);
      await tester.tap(find.text('生成历史'));
      await tester.pumpAndSettle();
      expect(find.text('预览 / 导出'), findsOneWidget);

      repo
        ..expired = true
        ..expiresAt = '2099-01-01T00:00:00Z';
      await tester.tap(find.byTooltip('刷新生成历史'));
      await tester.pumpAndSettle();
      expect(find.textContaining('已到期'), findsOneWidget);
      expect(find.text('预览 / 导出'), findsNothing);

      repo.historyOffline = true;
      await tester.tap(find.byTooltip('刷新生成历史'));
      await tester.pumpAndSettle();
      expect(find.textContaining('历史读取失败'), findsOneWidget);
      expect(find.textContaining('已到期'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'PDF deletion requires confirmation and retains UUID after unknown acknowledgement',
    (tester) async {
      final repo = FakeWorksheet()
        ..ready = true
        ..fail = true;
      await mount(tester, repo);
      await tester.tap(find.text('生成历史'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('永久删除 PDF'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(repo.deletes, isEmpty);
      for (var attempt = 0; attempt < 2; attempt++) {
        await tester.tap(find.text('永久删除 PDF'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认永久删除'));
        await tester.pumpAndSettle();
      }
      expect(repo.deletes.length, 2);
      expect(repo.deletes.first, repo.deletes.last);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'reopening the history recovers a deleting worksheet without making a fresh request',
    (tester) async {
      final repo = FakeWorksheet()
        ..ready = true
        ..deleting = true;
      await mount(tester, repo);
      await tester.tap(find.text('生成历史'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('查询 / 重试清理'));
      await tester.pumpAndSettle();
      expect(find.text('确认永久删除'), findsNothing);
      expect(repo.deletes, ['job:null']);
      expect(find.text('清理任务已排队，生成历史会继续更新。'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'A4 module and answer PDFs are inaccessible in ordinary child mode',
    (tester) async {
      final repo = FakeWorksheet();
      await mount(tester, repo, parent: false);
      expect(find.text('生成服务端 PDF'), findsNothing);
      expect(find.text('请先返回首页验证家长PIN'), findsOneWidget);
      expect(repo.creates, isEmpty);
    },
  );
  testWidgets('worksheet sources show the subject and distinguish pinyin', (
    tester,
  ) async {
    await mount(tester, FakeWorksheet());
    await tester.scrollUntilVisible(
      find.text('错题 · 数学'),
      250,
      scrollable: find
          .byWidgetPredicate(
            (widget) =>
                widget is Scrollable &&
                widget.axisDirection == AxisDirection.down,
          )
          .first,
    );
    expect(find.widgetWithText(CheckboxListTile, '错题 · 数学'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.widgetWithText(CheckboxListTile, '拼音词语'),
      190,
      scrollable: find
          .byWidgetPredicate(
            (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
          )
          .first,
    );
    expect(find.widgetWithText(CheckboxListTile, '拼音词语'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'mixed order can be changed and is frozen across an unknown-response retry',
    (tester) async {
      final repo = FakeWorksheet()..fail = true;
      await mount(tester, repo);
      await tester.scrollUntilVisible(
        find.text('已选 2/100 · 可拖动排序'),
        200,
        scrollable: find
            .byWidgetPredicate(
              (widget) =>
                  widget is Scrollable &&
                  widget.axisDirection == AxisDirection.down,
            )
            .first,
      );
      await tester.pumpAndSettle();
      final reorder = tester.widget<ReorderableListView>(
        find.byType(ReorderableListView),
      );
      // onReorderItem normalizes indices on newer SDKs; legacy callback remains for the minimum SDK.
      // ignore: deprecated_member_use
      reorder.onReorder!(0, 2);
      await tester.pumpAndSettle();
      await tester.tap(find.text('生成服务端 PDF'));
      await tester.pumpAndSettle();
      expect(repo.creates.single['ids'], ['q2', 'q1']);
      final config = repo.creates.single['config'] as Map;
      expect(config['margin_mm'], 12);
      expect(config['orientation'], 'portrait');
      expect(config['include_answers'], false);
      repo.fail = false;
      await tester.tap(find.text('重试同一份组卷'));
      await tester.pumpAndSettle();
      expect(repo.creates.length, 2);
      expect(repo.creates[0], repo.creates[1]);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'PDF preview save print and share hand off the same byte object',
    (tester) async {
      final repo = FakeWorksheet(), output = FakeOutput();
      await mount(
        tester,
        repo,
        output: output,
        screen: const WorksheetPdfScreen(
          id: 'job',
          familyId: 'family',
          childId: 'sibling',
        ),
      );
      expect(find.text('原始字节预览'), findsOneWidget);
      for (final label in ['下载保存', '打印', '分享文件']) {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }
      expect(output.exports, ['save', 'print', 'share']);
      expect(repo.downloadedChildren, List.filled(4, 'sibling'));
      expect(
        output.inputs.every((input) => identical(input, repo.bytes)),
        isTrue,
      );
    },
  );
  for (final action in {
    '下载保存': 'save',
    '打印': 'print',
    '分享文件': 'share',
  }.entries) {
    for (final expired in [false, true]) {
      testWidgets(
        '${action.value} closes on ${expired ? 'PIN expiry' : 'logout'}',
        (tester) async {
          final repo = FakeWorksheet(), output = CancellableOutput();
          const target = WorksheetPdfScreen(
            id: 'job',
            familyId: 'family',
            childId: 'sibling',
          );
          await mount(tester, repo, output: output, screen: target);
          await tester.tap(find.text(action.key));
          await tester.pump();
          expect(output.exports, [action.value]);
          expect(output.started.isCompleted, true);
          final request = await output.started.future;
          final scope = ProviderScope.containerOf(
            tester.element(find.byType(WorksheetPdfScreen)),
          );
          if (expired) {
            final until = scope.read(parentAuthorizedUntilProvider)!;
            final now = scope.read(parentAuthorizationNowProvider)();
            await tester.pump(
              until.difference(now) + const Duration(milliseconds: 5),
            );
          } else {
            scope.read(signingOutProvider.notifier).state = true;
            await tester.pump();
          }
          expect(output.cancelled, request);
          expect(find.text('已交给系统处理原始 PDF'), findsNothing);
        },
      );
    }
  }

  testWidgets(
    'mobile PDF exports bind identical bytes and the deadline to the active request',
    (tester) async {
      const channel = MethodChannel('learning_planet/worksheet_share');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      var completed = true;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'cancel' ? null : completed;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
      });
      final output = NativeWorksheetOutput();
      const name = 'worksheet-84b2f418-341e-43e9-966b-f365cfb78220.pdf';
      final bytes = Uint8List.fromList([1, 2, 3]);
      for (final action in WorksheetExportAction.values) {
        final request = 'request-${action.name}';
        expect(
          await output.run(
            action,
            bytes,
            name,
            request,
            remaining: const Duration(seconds: 3),
          ),
          true,
        );
        expect(calls.last.method, action.name);
        expect(calls.last.arguments, {
          'bytes': bytes,
          'filename': name,
          'job': name.substring(10, name.length - 4),
          'request': request,
          'remainingMs': 3000,
        });
        await output.cancel(request);
        expect(calls.last.method, 'cancel');
        expect(calls.last.arguments, {'request': request});
      }
      final previousCalls = calls.length;
      expect(
        await output.run(
          WorksheetExportAction.save,
          bytes,
          name,
          'expired',
          remaining: Duration.zero,
        ),
        false,
      );
      expect(calls.length, previousCalls);
      completed = false;
      expect(
        await output.run(WorksheetExportAction.share, bytes, name, 'child'),
        false,
      );
      expect(calls.last.arguments.containsKey('remainingMs'), false);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );
  for (final scenario in [
    ('下载保存', 'PIN'),
    ('打印', '孩子'),
    ('分享文件', '退出'),
    ('下载保存', '时限'),
  ]) {
    testWidgets(
      'delayed PDF ${scenario.$1} is discarded after ${scenario.$2} changes',
      (tester) async {
        final repo = FakeWorksheet()..ready = true;
        final output = FakeOutput();
        var now = DateTime.utc(2026);
        await mount(tester, repo, output: output, now: () => now);
        await tester.tap(find.text('生成历史'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('预览 / 导出'));
        await tester.pumpAndSettle();
        expect(find.text('原始字节预览'), findsOneWidget);
        final scope = ProviderScope.containerOf(
          tester.element(find.byType(WorksheetPdfScreen)),
        );
        final pending = repo.waitingForPdf = Completer<Uint8List>();
        await tester.tap(find.text(scenario.$1));
        await tester.pump();
        expect(find.textContaining('正在核对授权'), findsOneWidget);
        switch (scenario.$2) {
          case 'PIN':
            scope.read(parentAuthorizationRevisionProvider.notifier).state++;
          case '孩子':
            scope.read(selectedChildIdProvider.notifier).state = 'sibling';
          case '退出':
            scope.read(signingOutProvider.notifier).state = true;
          case '时限':
            now = DateTime.utc(2026, 1, 2);
        }
        await tester.pump();
        if (scenario.$2 == '孩子') {
          scope.read(selectedChildIdProvider.notifier).state = 'child';
          await tester.pump();
        }
        pending.complete(repo.bytes);
        await tester.pumpAndSettle();
        expect(output.exports, isEmpty);
        expect(find.text('原始字节预览'), findsNothing);
      },
    );
  }
  testWidgets('server withdrawal hides a previously previewed worksheet', (
    tester,
  ) async {
    final repo = FakeWorksheet(), output = FakeOutput();
    await mount(
      tester,
      repo,
      output: output,
      screen: const WorksheetPdfScreen(
        id: 'job',
        familyId: 'family',
        childId: 'child',
      ),
    );
    expect(find.text('原始字节预览'), findsOneWidget);
    final pending = repo.waitingForPdf = Completer<Uint8List>();
    await tester.tap(find.text('分享文件'));
    await tester.pump();
    pending.completeError(WorksheetFileUnavailable('PDF 已超过30天保留期'));
    await tester.pumpAndSettle();
    expect(output.exports, isEmpty);
    expect(find.text('原始字节预览'), findsNothing);
    expect(find.text('分享文件'), findsNothing);
  });

  testWidgets('changed server bytes are never exported from a stale preview', (
    tester,
  ) async {
    final repo = FakeWorksheet(), output = FakeOutput();
    await mount(
      tester,
      repo,
      output: output,
      screen: const WorksheetPdfScreen(
        id: 'job',
        familyId: 'family',
        childId: 'child',
      ),
    );
    repo.changed = true;
    await tester.tap(find.text('打印'));
    await tester.pumpAndSettle();
    expect(output.exports, isEmpty);
    expect(find.textContaining('文件已改变'), findsOneWidget);
  });
  test(
    'download rechecks server retention before reading file bytes',
    () async {
      final backend = MockSupabase();
      addTearDown(backend.close);
      await backend.signIn();
      final repository = SupabaseWorksheetRepository(backend.client);
      final bytes = Uint8List.fromList('%PDF-retention-test'.codeUnits);
      bool? expired = false;
      var returnedChild = 'child';
      var storageReads = 0;
      backend.handle = (request) {
        if (request.url.path == '/rest/v1/worksheet_job_history') {
          expect(request.url.queryParameters['id'], 'eq.job');
          expect(request.url.queryParameters['child_id'], 'eq.child');
          expect(request.url.queryParameters['select'], contains('is_expired'));
          return MockSupabase.json(request, {
            'child_id': returnedChild,
            'status': 'ready',
            'is_expired': expired,
            'pdf_path': 'file.pdf',
            'byte_size': bytes.length,
            'sha256': sha256.convert(bytes).toString(),
          });
        }
        expect(request.url.path, endsWith('/worksheets/file.pdf'));
        storageReads++;
        return http.Response.bytes(bytes, 200, request: request);
      };

      expect(await repository.download('job', 'child'), bytes);
      expired = true;
      await expectLater(
        repository.download('job', 'child'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('已超过'),
          ),
        ),
      );
      expired = null;
      await expectLater(
        repository.download('job', 'child'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('无法确认'),
          ),
        ),
      );
      expired = false;
      returnedChild = 'another-child';
      await expectLater(
        repository.download('job', 'child'),
        throwsA(isA<WorksheetFileUnavailable>()),
      );
      expect(storageReads, 1);
    },
  );
  test(
    'download integrity rejects modified bytes incorrect size and non PDF data',
    () {
      final bytes = Uint8List.fromList('%PDF-fixture'.codeUnits),
          hash = sha256
              .convert(Uint8List.fromList('%PDF-fixture'.codeUnits))
              .toString();
      verifyWorksheetBytes(bytes, bytes.length, hash);
      expect(
        () => verifyWorksheetBytes(bytes, bytes.length + 1, hash),
        throwsStateError,
      );
      expect(
        () => verifyWorksheetBytes(bytes, bytes.length, '0' * 64),
        throwsStateError,
      );
      expect(
        () => verifyWorksheetBytes(
          Uint8List(12),
          12,
          sha256.convert(Uint8List(12)).toString(),
        ),
        throwsStateError,
      );
    },
  );
}
