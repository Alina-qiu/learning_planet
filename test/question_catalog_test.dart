import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:learning_planet/features/worksheets/data/child_worksheet_repository.dart';
import 'package:learning_planet/features/worksheets/data/child_worksheet_receipts.dart';
import 'package:learning_planet/features/worksheets/presentation/worksheet_pdf_screen.dart';
import 'worksheet_test.dart' show FakeOutput, CancellableOutput;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' hide Family;
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:learning_planet/core/offline/family_access_state.dart';
import 'package:learning_planet/core/offline/offline_store.dart';
import 'package:learning_planet/features/auth_family/application/auth_providers.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/auth_family/domain/family.dart';
import 'package:learning_planet/features/tasks/application/task_providers.dart';
import 'package:learning_planet/features/tasks/data/task_repository.dart';
import 'package:learning_planet/features/worksheets/data/worksheet_repository.dart';
import 'package:learning_planet/features/worksheets/presentation/worksheet_screen.dart';
import 'package:learning_planet/features/wrong_questions/data/question_catalog.dart';
import 'package:learning_planet/features/wrong_questions/data/review_repository.dart';
import 'package:learning_planet/features/wrong_questions/presentation/review_hub_screen.dart';
import 'package:learning_planet/features/wrong_questions/presentation/review_session_screen.dart';
import 'review_module_test.dart' show FakeReviewRepository;
import 'support/mock_supabase.dart';
import 'widget_test.dart' show FakeFamilyRepository;
import 'package:learning_planet/features/worksheets/data/worksheet_question_titles.dart';

QuestionCatalogScope scope({
  String keyword = '',
  String child = 'child',
  String family = 'family',
  String kind = 'question',
}) => (
  child: child,
  family: family,
  kind: kind,
  subject: 'all',
  mastery: 'all',
  archive: 'all',
  keyword: keyword,
);
Map<String, dynamic> row(
  int index, {
  String child = 'child',
  String kind = 'question',
}) => {
  'id': 'question-$index',
  'child_id': child,
  'review_kind': kind,
  'final_text': '题目 $index',
  'archived': false,
  'subject': 'math',
  'mastery_status': 'practicing',
  'wrong_count': 1,
  'review_attempts': 0,
  'review_due_at': null,
};
Map<String, dynamic> response(
  QuestionCatalogScope s, {
  int count = 1,
  int start = 0,
  bool more = false,
  String owner = MockSupabase.firstUser,
}) => {
  'owner_id': owner,
  'child_id': s.child,
  'family_id': s.family,
  'filters': catalogFilters(s),
  'server_time': '2026-11-05T01:02:03Z',
  'items': [
    for (var i = start; i < start + count; i++)
      row(i, child: s.child, kind: s.kind),
  ],
  'next_cursor': more
      ? {
          'id': 'question-${start + count - 1}',
          'archived': false,
          'due_at': null,
        }
      : null,
};
const denied = PostgrestException(message: 'denied', code: '42501');

class CatalogTransactionStore extends OfflineStore {
  CatalogTransactionStore() : super(NativeDatabase.memory());
  void Function()? afterEviction;

  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) async {
    await super.customStatement(statement, args);
    if (statement.contains('OFFSET 12')) afterEviction?.call();
  }
}

class ScriptedCatalog implements QuestionCatalogRepository {
  ScriptedCatalog(this.read);
  final Future<QuestionCatalogPage> Function(
    QuestionCatalogScope,
    Map<String, dynamic>?,
  )
  read;
  @override
  Future<QuestionCatalogPage> page(
    QuestionCatalogScope scope, [
    Map<String, dynamic>? cursor,
  ]) => read(scope, cursor);
  @override
  void dispose() {}
}

class ScriptedChildWorksheets implements ChildWorksheetRepository {
  String get id => createKeys.last;
  final bytes = Uint8List.fromList('%PDF-child-worksheet'.codeUnits);
  final createKeys = <String>[], questionLists = <List<String>>[];
  final generated = <String>[];
  int downloads = 0;
  bool loseFirstReceipt = false, failFirstRender = false;
  String state = 'queued';

  @override
  Future<String> create(String child, List<String> ids, String key) async {
    expect(child, 'child');
    createKeys.add(key);
    questionLists.add(List.of(ids));
    if (loseFirstReceipt && createKeys.length == 1) {
      throw StateError('reply lost');
    }
    return id;
  }

  @override
  Future<void> generate(String child, String job) async {
    expect(child, 'child');
    expect(job, id);
    generated.add(job);
    state = failFirstRender && generated.length == 1 ? 'failed' : 'ready';
  }

  @override
  Future<Map<String, dynamic>> status(String child, String job) async {
    expect(child, 'child');
    expect(job, id);
    return {
      'id': id,
      'child_id': child,
      'status': state,
      'progress': state == 'ready' ? 100 : 0,
    };
  }

  @override
  Future<Uint8List> download(String child, String job) async {
    expect(child, 'child');
    expect(job, id);
    expect(state, 'ready');
    downloads++;
    return bytes;
  }
}

class WorksheetPinRepository extends FakeFamilyRepository {
  final deadline = DateTime.utc(2099, 6, 2);
  final releases = <({String family, DateTime deadline})>[];
  @override
  Future<ParentPinVerification> verifyParentPin({
    required String familyId,
    required String pin,
  }) async => ParentPinVerification(
    verified: pin == '2468',
    remainingAttempts: 4,
    authorizedUntil: pin == '2468' ? DateTime.utc(2100) : null,
    serverAuthorizedUntil: pin == '2468' ? deadline : null,
  );
  @override
  Future<void> releaseParentAuthorization({
    required String familyId,
    required DateTime serverAuthorizedUntil,
  }) async {
    releases.add((family: familyId, deadline: serverAuthorizedUntil));
  }

  @override
  Future<void> revokeParentAuthorization() async =>
      fail('A child handoff must release only its own grant');
}

void main() {
  test(
    'production provider reads only bounded RPC with filters and exact continuation',
    () async {
      final api = MockSupabase();
      await api.signIn();
      final s = scope(keyword: '  题目  ');
      api.handle = (request) {
        expect(request.url.path, '/rest/v1/rpc/question_catalog_page');
        final body = MockSupabase.body(request);
        expect(body['target_child_id'], 'child');
        expect(body['filters'], catalogFilters(s));
        return MockSupabase.json(
          request,
          response(
            s,
            start: body['cursor'] == null ? 0 : 50,
            count: body['cursor'] == null ? 50 : 1,
            more: body['cursor'] == null,
          ),
        );
      };
      final container = ProviderContainer(
        overrides: [
          reviewRepositoryProvider.overrideWithValue(
            SupabaseReviewRepository(api.client),
          ),
        ],
      );
      try {
        final repository = container.read(questionCatalogRepositoryProvider);
        final first = await repository.page(s);
        expect(first.items.length, 50);
        final second = await repository.page(s, first.next);
        expect(second.items.single['id'], 'question-50');
        expect(MockSupabase.body(api.calls.last)['cursor'], first.next);
        expect(api.calls.length, 2);
      } finally {
        container.dispose();
        await api.close();
      }
    },
  );

  test(
    'first page persists across reopen and offline results never offer uncached continuation',
    () async {
      final directory = await Directory.systemTemp.createTemp('catalog-test-');
      final file = File('${directory.path}/catalog.sqlite');
      var store = OfflineStore(NativeDatabase(file));
      final s = scope();
      try {
        final online = ScopedQuestionCatalog(
          store: store,
          owner: () => MockSupabase.firstUser,
          fetch: (_, _, _) async => response(s, count: 50, more: true),
        );
        await online.page(s);
        online.dispose();
        await store.close();
        store = OfflineStore(NativeDatabase(file));
        final offline = ScopedQuestionCatalog(
          store: store,
          owner: () => MockSupabase.firstUser,
          fetch: (_, _, _) async => throw const SocketException('offline'),
        );
        final restored = await offline.page(s);
        expect(restored.items.length, 50);
        expect(restored.offline, isTrue);
        expect(restored.next, isNull);
        expect(restored.syncedAt, DateTime.utc(2026, 11, 5, 1, 2, 3));
        await expectLater(
          offline.page(scope(keyword: 'new filter')),
          throwsA(isA<SocketException>()),
        );
        await expectLater(
          offline.page(s, {'id': 'question-49'}),
          throwsA(isA<SocketException>()),
        );
      } finally {
        await store.close();
        await directory.delete(recursive: true);
      }
    },
  );

  test(
    'permission and malformed replies discard cached first pages instead of offline fallback',
    () async {
      final store = OfflineStore(NativeDatabase.memory());
      final s = scope();
      Object? failure;
      var data = response(s);
      final repository = ScopedQuestionCatalog(
        store: store,
        owner: () => MockSupabase.firstUser,
        fetch: (_, _, _) async {
          if (failure != null) throw failure;
          return data;
        },
      );
      try {
        for (final error in [denied, StateError('invalid response')]) {
          failure = null;
          data = response(s);
          await repository.page(s);
          if (error is PostgrestException) {
            failure = error;
          } else {
            data = {...data, 'family_id': 'foreign'};
          }
          await expectLater(
            repository.page(s),
            throwsA(
              error is PostgrestException
                  ? isA<PostgrestException>()
                  : isA<StateError>(),
            ),
          );
          expect(
            await store.read(MockSupabase.firstUser, repository.cacheKey(s)),
            isNull,
          );
        }
      } finally {
        await store.close();
      }
    },
  );

  test(
    'catalog validates identity filters duplicate rows deletion and continuation metadata',
    () async {
      final s = scope();
      final variants = <Map<String, dynamic>>[
        {...response(s), 'owner_id': 'foreign'},
        {...response(s), 'child_id': 'other'},
        {...response(s), 'family_id': 'other'},
        {
          ...response(s),
          'filters': {...catalogFilters(s), 'archive': 'active'},
        },
        {
          ...response(s),
          'filters': {...catalogFilters(s), 'unknown': true},
        },
        {
          ...response(s),
          'items': [row(0), row(0)],
        },
        {
          ...response(s),
          'items': [
            {...row(0), 'deleting': true},
          ],
        },
        {
          ...response(s),
          'items': [row(0, kind: 'pinyin')],
        },
        {
          ...response(s),
          'items': [row(0, child: 'other')],
        },
        {...response(s), 'server_time': 'not-a-date'},
        response(s, count: 51),
        response(s, more: true),
        {
          ...response(s, count: 50),
          'next_cursor': {
            'id': 'question-0',
            'archived': false,
            'due_at': null,
          },
        },
      ];
      for (final invalid in variants) {
        final repository = ScopedQuestionCatalog(
          store: null,
          owner: () => MockSupabase.firstUser,
          fetch: (_, _, _) async => invalid,
        );
        await expectLater(repository.page(s), throwsStateError);
      }
    },
  );

  test(
    'cache retains only twelve filter first pages and scoped cleanup removes them',
    () async {
      final store = OfflineStore(NativeDatabase.memory());
      final repository = ScopedQuestionCatalog(
        store: store,
        owner: () => MockSupabase.firstUser,
        fetch: (child, filters, _) async => {
          ...response(
            scope(
              keyword: filters['keyword'] as String,
              child: child,
              family: child == 'other' ? 'other-family' : 'family',
            ),
            count: 0,
          ),
          'server_time': DateTime.utc(
            2026,
            11,
            5,
            0,
            0,
            int.tryParse(filters['keyword'] as String) ?? 0,
          ).toIso8601String(),
        },
      );
      try {
        await repository.page(scope(child: 'other', family: 'other-family'));
        for (var i = 0; i < 15; i++) {
          await repository.page(scope(keyword: '$i'));
        }
        final rows = await store
            .customSelect('SELECT cache_key FROM offline_cache')
            .get();
        expect(rows.length, 13);
        expect(
          await store.read(
            MockSupabase.firstUser,
            repository.cacheKey(scope(keyword: '0')),
          ),
          isNull,
        );
        expect(
          await store.read(
            MockSupabase.firstUser,
            repository.cacheKey(scope(keyword: '14')),
          ),
          isNotNull,
        );
        await store.removeReviewCache(MockSupabase.firstUser, childId: 'child');
        expect(
          (await store
                  .customSelect('SELECT cache_key FROM offline_cache')
                  .get())
              .length,
          1,
        );
        await repository.page(scope());
        await store.removeChildData('child');
        expect(
          (await store
                  .customSelect('SELECT cache_key FROM offline_cache')
                  .get())
              .length,
          1,
        );
        await expectLater(repository.page(scope()), throwsStateError);
        await store.applyFamilyAccess(MockSupabase.firstUser, [
          FamilyAccessState(
            familyId: 'other-family',
            version: 2,
            active: false,
            lastRevokedVersion: 2,
            childIds: {'other'},
          ),
        ]);
        expect(
          await store.read(
            MockSupabase.firstUser,
            repository.cacheKey(scope(child: 'other', family: 'other-family')),
          ),
          isNull,
        );
        await expectLater(
          repository.page(scope(child: 'other', family: 'other-family')),
          throwsStateError,
        );
      } finally {
        await store.close();
      }
    },
  );

  test(
    'delayed responses cannot restore snapshots after owner disposal child or membership changes',
    () async {
      for (final change in [
        'owner',
        'dispose',
        'review',
        'child',
        'family',
        'account',
      ]) {
        final store = OfflineStore(NativeDatabase.memory());
        String? owner = MockSupabase.firstUser;
        final started = Completer<void>(),
            reply = Completer<Map<String, dynamic>>();
        final repository = ScopedQuestionCatalog(
          store: store,
          owner: () => owner,
          fetch: (_, _, _) {
            started.complete();
            return reply.future;
          },
        );
        try {
          final pending = repository.page(scope());
          final rejected = expectLater(pending, throwsStateError);
          await started.future;
          switch (change) {
            case 'owner':
              owner = MockSupabase.secondUser;
            case 'dispose':
              repository.dispose();
            case 'review':
              await store.removeReviewCache(MockSupabase.firstUser);
            case 'child':
              await store.removeChildData('child');
            case 'account':
              await store.removeAccountData(MockSupabase.firstUser, 'job');
            case 'family':
              await store.applyFamilyAccess(MockSupabase.firstUser, [
                FamilyAccessState(
                  familyId: 'family',
                  version: 2,
                  active: false,
                  lastRevokedVersion: 2,
                  childIds: {'child'},
                ),
              ]);
          }
          reply.complete(response(scope()));
          await rejected;
          expect(
            await store.read(
              MockSupabase.firstUser,
              repository.cacheKey(scope()),
            ),
            isNull,
          );
        } finally {
          await store.close();
        }
      }
    },
  );

  test(
    'an owner change during eviction rolls back the new first page and restores the evicted page',
    () async {
      final store = CatalogTransactionStore();
      String owner = MockSupabase.firstUser;
      final repository = ScopedQuestionCatalog(
        store: store,
        owner: () => owner,
        fetch: (_, filters, _) async {
          final keyword = filters['keyword'] as String;
          return {
            ...response(scope(keyword: keyword), count: 0),
            'server_time': DateTime.utc(
              2026,
              11,
              5,
              0,
              int.parse(keyword),
            ).toIso8601String(),
          };
        },
      );
      try {
        for (var i = 0; i < 12; i++) {
          await repository.page(scope(keyword: '$i'));
        }
        store.afterEviction = () {
          owner = MockSupabase.secondUser;
        };
        await expectLater(
          repository.page(scope(keyword: '12')),
          throwsStateError,
        );
        final rows = await store
            .customSelect('SELECT cache_key FROM offline_cache')
            .get();
        expect(rows.map((r) => r.read<String>('cache_key')).toSet(), {
          for (var i = 0; i < 12; i++)
            repository.cacheKey(scope(keyword: '$i')),
        });
      } finally {
        await store.close();
      }
    },
  );

  test(
    'an older filter request cannot overwrite the refreshed page cache',
    () async {
      final store = OfflineStore(NativeDatabase.memory());
      final started = Completer<void>(),
          oldReply = Completer<Map<String, dynamic>>();
      var call = 0;
      final repository = ScopedQuestionCatalog(
        store: store,
        owner: () => MockSupabase.firstUser,
        fetch: (_, _, _) {
          if (++call == 1) {
            started.complete();
            return oldReply.future;
          }
          return Future.value(response(scope(), start: 10));
        },
      );
      try {
        final old = repository.page(scope());
        final rejected = expectLater(old, throwsStateError);
        await started.future;
        expect(
          (await repository.page(scope())).items.single['id'],
          'question-10',
        );
        oldReply.complete(response(scope()));
        await rejected;
        expect(
          (await store.read(
            MockSupabase.firstUser,
            repository.cacheKey(scope()),
          ))!['items'][0]['id'],
          'question-10',
        );
      } finally {
        await store.close();
      }
    },
  );

  test(
    'load more retains records on transport failure retries deduplicates and hides denied data',
    () async {
      var call = 0;
      final firstRead = Completer<QuestionCatalogPage>();
      final repository = ScriptedCatalog((_, cursor) async {
        call++;
        if (call == 1) return firstRead.future;
        if (call == 2) throw const SocketException('offline');
        if (call == 4) throw denied;
        expect(cursor, {'id': 'question-49'});
        return QuestionCatalogPage(
          items: [row(49), row(50)],
          syncedAt: DateTime.utc(2026),
          next: {'id': 'question-50'},
        );
      });
      final controller = QuestionCatalogController(repository, scope());
      firstRead.complete(
        QuestionCatalogPage(
          items: [for (var i = 0; i < 50; i++) row(i)],
          syncedAt: DateTime.utc(2026),
          next: {'id': 'question-49'},
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await controller.load(more: true);
      expect(controller.state.value!.items.length, 50);
      expect(controller.state.value!.error, isNotNull);
      await controller.load(more: true);
      expect(controller.state.value!.items.length, 51);
      expect(controller.state.value!.error, isNull);
      await controller.load(more: true);
      expect(controller.state.hasError, isTrue);
      controller.dispose();
    },
  );

  test('controller refresh and disposal fence late continuations', () async {
    final replies = <Completer<QuestionCatalogPage>>[];
    final controller = QuestionCatalogController(
      ScriptedCatalog((_, _) {
        final reply = Completer<QuestionCatalogPage>();
        replies.add(reply);
        return reply.future;
      }),
      scope(),
    );
    final refresh = controller.load();
    replies[1].complete(
      QuestionCatalogPage(items: [row(10)], syncedAt: DateTime.utc(2026)),
    );
    await refresh;
    replies[0].complete(
      QuestionCatalogPage(items: [row(0)], syncedAt: DateTime.utc(2026)),
    );
    await Future<void>.delayed(Duration.zero);
    expect(controller.state.value!.items.single['id'], 'question-10');
    final last = controller.load();
    controller.dispose();
    replies[2].complete(
      QuestionCatalogPage(items: [], syncedAt: DateTime.utc(2026)),
    );
    await last;
  });

  testWidgets(
    'cached question dates follow their family across midnight and after switching families',
    (tester) async {
      final selected = ValueNotifier('shanghai');
      addTearDown(selected.dispose);
      final directory = Completer<List<Family>>();
      final catalog = ScriptedCatalog(
        (scope, _) async => QuestionCatalogPage(
          items: [
            {
              ...row(0, child: scope.child, kind: scope.kind),
              'review_due_at': scope.kind == 'pinyin'
                  ? '2026-07-02T06:30:00Z'
                  : '2026-12-01T16:00:00+00:00',
              'final_text': scope.kind == 'pinyin' ? '银行' : '题目 ${scope.child}',
              'subject': scope.kind == 'pinyin' ? 'chinese' : 'math',
              'pronunciation_context': '我去银行。',
              'mastery_status': 'review_due',
            },
          ],
          syncedAt: DateTime.utc(2026),
          offline: true,
        ),
      );
      await mountCatalog(
        tester,
        catalog,
        authorized: false,
        families: () => directory.future,
        home: ValueListenableBuilder<String>(
          valueListenable: selected,
          builder: (_, family, _) =>
              ReviewHubScreen(childId: 'kid-$family', familyId: family),
        ),
      );
      Future<void> open(String title) async {
        final tile = find.widgetWithText(ListTile, title);
        await tester.scrollUntilVisible(
          tile,
          150,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.ensureVisible(tile);
        await tester.tap(tile);
        await tester.pumpAndSettle();
        expect(find.text('错题详情'), findsOneWidget);
      }

      await open('题目 kid-shanghai');
      expect(find.textContaining('家庭时区待确认'), findsOneWidget);
      directory.complete([
        for (final entry in {
          'pacific': 'America/Los_Angeles',
          'shanghai': 'Asia/Shanghai',
        }.entries)
          Family(
            id: entry.key,
            name: entry.key,
            timezone: entry.value,
            children: const [],
          ),
      ]);
      await tester.pumpAndSettle();
      expect(find.textContaining('2026-12-02 00:00'), findsOneWidget);
      expect(find.textContaining('学科：数学'), findsOneWidget);
      expect(find.textContaining('掌握状态：待复习'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.textContaining('2026-12-02 00:00'), findsOneWidget);
      await open('题目 kid-shanghai');
      selected.value = 'pacific';
      await tester.pumpAndSettle();
      expect(find.text('错题详情'), findsNothing);
      await open('题目 kid-pacific');
      expect(find.textContaining('2026-12-01 08:00'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('拼音词库'));
      await tester.pumpAndSettle();
      await open('银行');
      expect(find.textContaining('2026-07-01 23:30'), findsOneWidget);
      expect(find.textContaining('学科：语文'), findsOneWidget);
    },
  );
  testWidgets(
    'unknown family timezone and unscheduled cached questions never borrow a device date',
    (tester) async {
      await mountCatalog(
        tester,
        ScriptedCatalog(
          (scope, _) async => QuestionCatalogPage(
            items: [
              {...row(0), 'review_due_at': '2026-12-01T16:00:00Z'},
              {...row(1), 'mastery_status': 'mastered'},
              {
                ...row(2),
                'archived': true,
                'review_due_at': '2026-12-01T16:00:00Z',
              },
            ],
            syncedAt: DateTime.utc(2026),
          ),
        ),
        authorized: false,
        families: () async => [
          const Family(
            id: 'family',
            name: '家庭',
            timezone: 'Missing/Location',
            children: [],
          ),
        ],
      );
      await tester.scrollUntilVisible(
        find.text('题目 1'),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.textContaining('家庭时区待确认'), findsOneWidget);
      expect(find.textContaining('暂无安排'), findsOneWidget);
      expect(find.textContaining('2026-12-01'), findsNothing);
      final archived = find.widgetWithText(ListTile, '题目 2（已归档）');
      await tester.scrollUntilVisible(
        archived,
        100,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.textContaining('已归档，暂停复习'), findsOneWidget);
      await tester.ensureVisible(archived);
      await tester.tap(archived);
      await tester.pumpAndSettle();
      expect(find.textContaining('已归档，暂停复习'), findsOneWidget);
      expect(find.textContaining('家庭时区待确认'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  for (final scale in [1.0, 2.0]) {
    testWidgets(
      'a late overview leaves the first question tappable at the same point at scale $scale',
      (tester) async {
        tester.view.physicalSize = Size(
          scale == 1 ? 400 : 320,
          scale == 1 ? 960 : 780,
        );
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final overview = Completer<Map<String, dynamic>>();
        final catalog = ScriptedCatalog(
          (scope, _) async => QuestionCatalogPage(
            items: [for (var i = 0; i < 5; i++) row(i, child: scope.child)],
            syncedAt: DateTime.utc(2026),
          ),
        );
        await mountCatalog(
          tester,
          catalog,
          scale: scale,
          authorized: false,
          overview: (_) => overview.future,
          settle: false,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 32));
        final first = find.widgetWithText(ListTile, '题目 0');
        if (first.hitTestable().evaluate().isEmpty) {
          await tester.scrollUntilVisible(
            first,
            120,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.ensureVisible(first);
          await tester.pump();
        }
        expect(first.hitTestable(), findsOneWidget);
        final before = tester.getRect(first);
        overview.complete({
          'due': 8,
          'backlog': 23,
          'task_id': 'task',
          'reminder': {'allowed': true, 'remind_local': '明天 13:00'},
        });
        await tester.pumpAndSettle();
        expect(tester.getRect(first), before);
        await tester.tapAt(before.center);
        await tester.pumpAndSettle();
        expect(find.text('错题详情'), findsOneWidget);
        expect(find.text('题目 0'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }
  testWidgets(
    'today review opens and retries while the catalog is waiting; offline reminders remain disabled',
    (tester) async {
      final page = Completer<QuestionCatalogPage>();
      final children = <String>[];
      await mountCatalog(
        tester,
        ScriptedCatalog((_, _) => page.future),
        authorized: false,
        settle: false,
        overview: (child) async {
          children.add(child);
          if (children.length == 1) throw StateError('概览暂不可用');
          return {
            'due': 4,
            'backlog': 9,
            'task_id': 'saved-task',
            'offline_cache': true,
            'reminder': {'allowed': true},
          };
        },
      );
      await tester.pump();
      expect(children, isEmpty);
      await tester.tap(find.text('今日复习'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(children, ['child']);
      expect(find.textContaining('概览暂不可用'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await tester.pump();
      await tester.pump();
      expect(children, ['child', 'child']);
      expect(find.text('今日待复习 4 题 · 积压 9 题'), findsOneWidget);
      expect(find.text('离线缓存；已缓存题目可作答，判定与奖励联网确认'), findsOneWidget);
      expect(find.text('去复习'), findsOneWidget);
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, '联网后可设置稍后提醒'))
            .onPressed,
        isNull,
      );
      page.complete(
        QuestionCatalogPage(items: [row(0)], syncedAt: DateTime.utc(2026)),
      );
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      expect(find.text('离线 · 待复习 4 题 · 积压 9 题'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'switching child before the sheet first paints never subscribes to the old overview',
    (tester) async {
      final child = ValueNotifier('first'),
          firstPage = Completer<QuestionCatalogPage>();
      addTearDown(child.dispose);
      final requested = <String>[];
      await mountCatalog(
        tester,
        ScriptedCatalog(
          (s, _) async => s.child == 'first'
              ? firstPage.future
              : QuestionCatalogPage(
                  items: [row(0, child: s.child)],
                  syncedAt: DateTime.utc(2026),
                ),
        ),
        currentChild: child,
        settle: false,
        authorized: false,
        overview: (id) async {
          requested.add(id);
          return {'due': 2, 'backlog': 0};
        },
      );
      await tester.pump();
      expect(requested, isEmpty);
      await tester.tap(find.text('今日复习'));
      child.value = 'second';
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
      expect(requested, ['second']);
      firstPage.complete(
        QuestionCatalogPage(items: [], syncedAt: DateTime.utc(2026)),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'a child change resets visible filters and cancels the old pending search',
    (tester) async {
      final child = ValueNotifier('first'), calls = <QuestionCatalogScope>[];
      addTearDown(child.dispose);
      await mountCatalog(
        tester,
        ScriptedCatalog((scope, _) async {
          calls.add(scope);
          return QuestionCatalogPage(
            items: [row(0, child: scope.child)],
            syncedAt: DateTime.utc(2026),
          );
        }),
        currentChild: child,
        authorized: false,
      );
      await tester.enterText(find.byType(TextField), '已提交的关键词');
      await tester.pump(const Duration(milliseconds: 310));
      await tester.pumpAndSettle();
      final subjects = find.byType(DropdownButton<String>).first;
      await tester.ensureVisible(subjects);
      await tester.tap(subjects);
      await tester.pumpAndSettle();
      await tester.tap(find.text('数学').last);
      await tester.pumpAndSettle();
      expect(calls.last.subject, 'math');
      expect(calls.last.keyword, '已提交的关键词');
      await tester.enterText(find.byType(TextField), '尚在等待的关键词');
      child.value = 'second';
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      final second = calls.where((s) => s.child == 'second').toList();
      expect(second, isNotEmpty);
      expect(
        second.every(
          (s) =>
              s.keyword.isEmpty &&
              s.subject == 'all' &&
              s.mastery == 'all' &&
              s.archive == 'all',
        ),
        isTrue,
      );
      expect(calls.where((s) => s.keyword == '尚在等待的关键词'), isEmpty);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        isEmpty,
      );
      expect(tester.widget<DropdownButton<String>>(subjects).value, 'all');
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'changing children dismisses the old overview and goes to the new child review',
    (tester) async {
      final currentChild = ValueNotifier('first');
      addTearDown(currentChild.dispose);
      await mountCatalog(
        tester,
        ScriptedCatalog(
          (scope, _) async => QuestionCatalogPage(
            items: [row(0, child: scope.child)],
            syncedAt: DateTime.utc(2026),
          ),
        ),
        currentChild: currentChild,
        authorized: false,
        overview: (child) async => {
          'due': child == 'first' ? 3 : 7,
          'backlog': 0,
          'task_id': 'task-$child',
        },
      );
      await tester.tap(find.text('今日复习'));
      await tester.pumpAndSettle();
      expect(find.text('今日待复习 3 题 · 积压 0 题'), findsOneWidget);
      currentChild.value = 'second';
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
      await tester.tap(find.text('今日复习'));
      await tester.pumpAndSettle();
      expect(find.text('今日待复习 7 题 · 积压 0 题'), findsOneWidget);
      await tester.tap(find.text('去复习'));
      await tester.pumpAndSettle();
      final session = tester.widget<ReviewSessionScreen>(
        find.byType(ReviewSessionScreen),
      );
      expect(
        (session.childId, session.familyId, session.taskId),
        ('second', 'family', 'task-second'),
      );
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'thousand-record hub builds visible cards only and remains scrollable at double text size',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final repository = ScriptedCatalog(
        (s, _) async => QuestionCatalogPage(
          items: s.kind == 'pinyin'
              ? []
              : [for (var i = 0; i < 1000; i++) row(i)],
          syncedAt: DateTime.utc(2026),
          offline: true,
        ),
      );
      await mountCatalog(tester, repository, scale: 2);
      expect(find.text('题目 999'), findsNothing);
      await tester.scrollUntilVisible(
        find.text('题目 0'),
        220,
        scrollable: find.byType(Scrollable).first,
        maxScrolls: 25,
      );
      expect(find.byType(Card).evaluate().length, lessThan(12));
      expect(find.textContaining('仅包含该筛选最近同步'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'search debounces and the unopened tab reads the current filters on entry',
    (tester) async {
      final calls = <QuestionCatalogScope>[];
      final repository = ScriptedCatalog((s, _) async {
        calls.add(s);
        return QuestionCatalogPage(items: [], syncedAt: DateTime.utc(2026));
      });
      await mountCatalog(tester, repository);
      expect(calls.map((s) => s.kind), ['question']);
      await tester.enterText(find.byType(TextField), '银行');
      await tester.pump(const Duration(milliseconds: 200));
      expect(calls.where((s) => s.keyword == '银行'), isEmpty);
      await tester.pump(const Duration(milliseconds: 110));
      await tester.pumpAndSettle();
      expect(calls.where((s) => s.keyword == '银行').map((s) => s.kind), [
        'question',
      ]);
      await tester.tap(find.text('拼音词库'));
      await tester.pumpAndSettle();
      expect(calls.where((s) => s.keyword == '银行').map((s) => s.kind), [
        'question',
        'pinyin',
      ]);
      expect(tester.takeException(), isNull);
      await tester.enterText(find.byType(TextField), 'pending');
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      expect(calls.where((s) => s.keyword == 'pending'), isEmpty);
    },
  );

  group('child worksheet', () {
    const family = Family(
      id: 'family',
      name: '家',
      timezone: 'Asia/Shanghai',
      children: [
        ChildProfile(id: 'child', familyId: 'family', nickname: '甲', grade: 2),
        ChildProfile(
          id: 'sibling',
          familyId: 'family',
          nickname: '乙',
          grade: 3,
        ),
      ],
    );
    final account = StateProvider<String?>((_) => 'first');

    Future<ProviderContainer> mount(
      WidgetTester tester, {
      required void Function() historyRead,
      WorksheetPinRepository? pins,
      List<Override> overrides = const [],
    }) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 1500);
      addTearDown(tester.view.reset);
      final store = OfflineStore(NativeDatabase.memory());
      addTearDown(store.close);
      final repo = ScriptedCatalog((scope, _) async {
        final pinyin = scope.kind == 'pinyin';
        return QuestionCatalogPage(
          items: [
            {
              ...row(pinyin ? 2 : 1),
              'final_text': pinyin ? '银行' : '7 + 2 = ?',
              'pronunciation_context': pinyin ? '我去银行存钱。' : null,
              'ai_generated': !pinyin,
              'answers': ['不应展示的参考答案'],
              'explanation': '不应展示的解析',
            },
          ],
          syncedAt: DateTime.utc(2026),
        );
      });
      await mountCatalog(
        tester,
        repo,
        authorized: null,
        families: () async => [family],
        overrides: [
          authAccountIdProvider.overrideWith((ref) => ref.watch(account)),
          childWorksheetReceiptsProvider.overrideWithValue(
            ChildWorksheetReceipts(store),
          ),
          familyRepositoryProvider.overrideWithValue(
            pins ?? WorksheetPinRepository(),
          ),
          worksheetHistoryProvider.overrideWith((_, _) async {
            historyRead();
            return [];
          }),
          worksheetQuestionTitlesProvider.overrideWith(
            (_, _) async => {'question-1': '7 + 2 = ?', 'question-2': '银行'},
          ),
          ...overrides,
        ],
      );
      return ProviderScope.containerOf(
        tester.element(find.byType(ReviewHubScreen)),
      );
    }

    Future<void> tap(WidgetTester tester, Finder target) async {
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    Future<void> pickFirst(WidgetTester tester) async {
      await tap(tester, find.text('选题组练习卷'));
      await tap(
        tester,
        find.byKey(const ValueKey('child-worksheet-question-1')),
      );
    }

    testWidgets(
      'mixes catalog filters, previews public prompts, and hands the chosen order to a verified parent',
      (tester) async {
        var privateReads = 0;
        final pins = WorksheetPinRepository();
        final container = await mount(
          tester,
          historyRead: () => privateReads++,
          pins: pins,
        );
        await pickFirst(tester);
        await tester.drag(find.byType(NestedScrollView), const Offset(0, 850));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '银行');
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pumpAndSettle();
        await tap(tester, find.text('拼音词库'));
        await tap(
          tester,
          find.byKey(const ValueKey('child-worksheet-question-2')),
        );
        await tap(tester, find.text('查看练习卷（2）'));
        expect(find.text('1. 【AI生成·家长已审核】7 + 2 = ?'), findsOneWidget);
        expect(find.text('2. 写出“银行”的拼音。\n语境：我去银行存钱。'), findsOneWidget);
        expect(find.textContaining('不应展示'), findsNothing);
        expect(find.text('生成历史'), findsNothing);
        final start = tester.getCenter(find.byTooltip('拖动第1题排序'));
        final end = tester.getCenter(find.byTooltip('拖动第2题排序'));
        await tester.timedDragFrom(
          start,
          end - start + const Offset(0, 24),
          const Duration(milliseconds: 600),
        );
        await tester.pumpAndSettle();
        expect(find.text('2. 【AI生成·家长已审核】7 + 2 = ?'), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tap(tester, find.text('查看练习卷（2）'));
        expect(find.text('2. 【AI生成·家长已审核】7 + 2 = ?'), findsOneWidget);
        await tap(tester, find.text('请家长设置答案和解析'));
        await tap(tester, find.text('取消'));
        expect(find.text('我的练习卷'), findsOneWidget);
        expect(find.text('生成历史'), findsNothing);
        expect(privateReads, 0);
        await tap(tester, find.text('请家长设置答案和解析'));
        await tester.enterText(find.byType(TextField).last, '2468');
        await tap(tester, find.text('验证'));
        final parent = tester.widget<WorksheetScreen>(
          find.byType(WorksheetScreen),
        );
        expect(parent.initialQuestionIds, ['question-2', 'question-1']);
        expect(parent.childId, 'child');
        expect(parent.familyId, 'family');
        expect(pins.releases, isEmpty);
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(container.read(parentModeProvider), false);
        expect(pins.releases, [(family: 'family', deadline: pins.deadline)]);
        await tap(tester, find.text('请家长设置答案和解析'));
        expect(find.text('输入家长 PIN'), findsOneWidget);
        await tap(tester, find.text('取消'));
        await tap(tester, find.byTooltip('移除第2题'));
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.text('查看练习卷（1）'), findsOneWidget);
        expect(find.text('批量归档'), findsNothing);
        expect(find.text('A4组卷与PDF'), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );
    testWidgets(
      'child generates and exports an answer-free PDF with same-key recovery and no parent history',
      (tester) async {
        final works = ScriptedChildWorksheets()
          ..loseFirstReceipt = true
          ..failFirstRender = true;
        final output = FakeOutput();
        final container = await mount(
          tester,
          historyRead: () => fail('child read private history'),
          overrides: [
            childWorksheetRepositoryProvider.overrideWithValue(works),
            worksheetOutputProvider.overrideWithValue(output),
            worksheetPreviewBuilderProvider.overrideWithValue((bytes) {
              expect(bytes, works.bytes);
              return const Text('示例无答案 PDF');
            }),
          ],
        );
        await pickFirst(tester);
        await tap(tester, find.text('拼音词库'));
        await tap(
          tester,
          find.byKey(const ValueKey('child-worksheet-question-2')),
        );
        await tap(tester, find.text('查看练习卷（2）'));
        await tap(tester, find.byTooltip('上移第2题'));
        await tap(tester, find.text('生成无答案 PDF'));
        expect(find.text('重试同一份练习卷'), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tap(tester, find.text('查看练习卷（2）'));
        await tap(tester, find.text('生成无答案 PDF'));
        expect(find.text('生成失败，可以重试同一份练习卷。'), findsOneWidget);
        await tap(tester, find.text('重试同一份练习卷'));
        expect(find.text('示例无答案 PDF'), findsOneWidget);
        expect(find.text('输入家长 PIN'), findsNothing);
        expect(container.read(parentModeProvider), false);
        expect(works.createKeys, hasLength(2));
        expect(works.createKeys.toSet(), hasLength(1));
        expect(
          works.questionLists,
          List.filled(2, ['question-2', 'question-1']),
        );
        expect(works.generated, List.filled(2, works.id));
        for (final button in ['下载保存', '打印', '分享文件']) {
          await tap(tester, find.text(button));
        }
        expect(output.exports, ['save', 'print', 'share']);
        expect(output.inputs, List.filled(3, works.bytes));
        expect(works.downloads, 4);
        await tester.pumpWidget(const SizedBox());
      },
    );
    testWidgets(
      'child answer-free worksheet share closes when the account changes',
      (tester) async {
        final works = ScriptedChildWorksheets();
        final output = CancellableOutput();
        final container = await mount(
          tester,
          historyRead: () => fail('child read private history'),
          overrides: [
            childWorksheetRepositoryProvider.overrideWithValue(works),
            worksheetOutputProvider.overrideWithValue(output),
            worksheetPreviewBuilderProvider.overrideWithValue(
              (_) => const Text('孩子可见的卷'),
            ),
          ],
        );
        await pickFirst(tester);
        await tap(tester, find.text('查看练习卷（1）'));
        await tap(tester, find.text('生成无答案 PDF'));
        await tap(tester, find.text('分享文件'));
        final request = await output.started.future;
        container.read(account.notifier).state = 'another';
        await tester.pumpAndSettle();
        expect(find.text('孩子可见的卷'), findsNothing);
        expect(find.text('下载保存'), findsNothing);
        expect(output.cancelled, request);
        await tester.pumpWidget(const SizedBox());
      },
    );
    testWidgets('leaving a handoff cannot release a later parent grant', (
      tester,
    ) async {
      final pins = WorksheetPinRepository();
      final container = await mount(tester, historyRead: () {}, pins: pins);
      await pickFirst(tester);
      await tap(tester, find.text('查看练习卷（1）'));
      await tap(tester, find.text('请家长设置答案和解析'));
      await tester.enterText(find.byType(TextField).last, '2468');
      await tap(tester, find.text('验证'));
      expect(find.byType(WorksheetScreen), findsOneWidget);
      container.read(parentAuthorizationRevisionProvider.notifier).state++;
      container.read(parentAuthorizedUntilProvider.notifier).state =
          DateTime.utc(2099);
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(pins.releases, isEmpty);
      expect(container.read(parentModeProvider), true);
      await tester.pumpWidget(const SizedBox());
    });
    for (final accountChanged in [true, false]) {
      testWidgets(
        'invalidates a pending PIN and discards selection after switching ${accountChanged ? "account" : "child"}',
        (tester) async {
          final container = await mount(
            tester,
            historyRead: () =>
                fail('Read parent worksheets after a scope change'),
          );
          await pickFirst(tester);
          await tap(tester, find.text('查看练习卷（1）'));
          await tap(tester, find.text('请家长设置答案和解析'));
          await tester.enterText(find.byType(TextField).last, '2468');
          if (accountChanged) {
            container.read(account.notifier).state = 'other';
          } else {
            container.read(selectedChildIdProvider.notifier).state = 'sibling';
          }
          await tester.pumpAndSettle();
          if (find.text('验证').evaluate().isNotEmpty) {
            await tap(tester, find.text('验证'));
          }
          expect(find.byType(WorksheetScreen), findsNothing);
          expect(container.read(parentModeProvider), false);
          expect(find.text('查看练习卷（1）'), findsNothing);
          await tester.drag(
            find.byType(NestedScrollView),
            const Offset(0, 900),
          );
          await tester.pumpAndSettle();
          expect(find.text('选题组练习卷'), findsOneWidget);
          await tester.pumpWidget(const SizedBox());
        },
      );
    }
  });

  for (final pinyin in [false, true]) {
    testWidgets(
      'A4 preserves the visible catalog tab, filters and just-typed search (pinyin=$pinyin)',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(800, 1200);
        addTearDown(tester.view.reset);
        final catalog = ScriptedCatalog(
          (s, _) async =>
              QuestionCatalogPage(items: [], syncedAt: DateTime.utc(2026)),
        );
        await mountCatalog(
          tester,
          catalog,
          overrides: [
            authAccountIdProvider.overrideWithValue('parent'),
            parentAuthorizedUntilProvider.overrideWith(
              (_) => DateTime.utc(2100),
            ),
            worksheetHistoryProvider.overrideWith((_, _) async => []),
          ],
          families: () async => const [
            Family(
              id: 'family',
              name: '示例家庭',
              timezone: 'Asia/Shanghai',
              children: [
                ChildProfile(
                  id: 'child',
                  familyId: 'family',
                  nickname: '小星',
                  grade: 2,
                ),
              ],
            ),
          ],
        );
        if (pinyin) {
          await tester.tap(find.text('拼音词库'));
          await tester.pumpAndSettle();
        }
        Future<void> choose(int index, String label) async {
          final field = find.byType(DropdownButton<String>).at(index);
          await tester.tap(field);
          await tester.pumpAndSettle();
          await tester.tap(find.text(label).last);
          await tester.pumpAndSettle();
        }

        await choose(0, '语文');
        await choose(1, '待复习');
        await choose(2, '未归档');
        await tester.enterText(find.byType(TextField), '  银行  ');
        final open = find.text('A4组卷与PDF');
        await tester.tap(open);
        await tester.pumpAndSettle();
        final sheet = tester.widget<WorksheetScreen>(
          find.byType(WorksheetScreen),
        );
        expect(sheet.initialScope, (
          child: 'child',
          family: 'family',
          kind: pinyin ? 'pinyin' : 'question',
          subject: 'chinese',
          mastery: 'review_due',
          archive: 'active',
          keyword: '银行',
        ));
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'list footer loads next page without replacing first page records',
    (tester) async {
      var continued = false;
      final repository = ScriptedCatalog((s, cursor) async {
        if (s.kind == 'pinyin') {
          return QuestionCatalogPage(items: [], syncedAt: DateTime.utc(2026));
        }
        continued |= cursor != null;
        return QuestionCatalogPage(
          items: cursor == null ? [row(0)] : [row(1)],
          syncedAt: DateTime.utc(2026),
          next: cursor == null ? {'id': 'question-0'} : null,
        );
      });
      await mountCatalog(tester, repository);
      await tester.scrollUntilVisible(
        find.text('继续查看（已加载1条）'),
        200,
        scrollable: find.byType(Scrollable).first,
        maxScrolls: 20,
      );
      await tester.tap(find.text('继续查看（已加载1条）'));
      await tester.pumpAndSettle();
      expect(continued, isTrue);
      expect(find.text('题目 0'), findsOneWidget);
      expect(find.text('题目 1'), findsOneWidget);
      expect(find.text('继续查看（已加载1条）'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}

Future<void> mountCatalog(
  WidgetTester tester,
  QuestionCatalogRepository repository, {
  double scale = 1,
  bool? authorized = true,
  Future<Map<String, dynamic>> Function(String)? overview,
  Future<List<Family>> Function()? families,
  Widget? home,
  bool settle = true,
  ValueNotifier<String>? currentChild,
  List<Override> overrides = const [],
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        questionCatalogRepositoryProvider.overrideWithValue(repository),
        if (families != null) familiesProvider.overrideWith((_) => families()),
        reviewRepositoryProvider.overrideWithValue(FakeReviewRepository()),
        taskRepositoryProvider.overrideWithValue(
          const UnconfiguredTaskRepository(),
        ),
        if (authorized != null)
          activeParentFamilyProvider.overrideWithValue(
            authorized ? 'family' : null,
          ),
        if (overview != null)
          reviewOverviewProvider.overrideWith((_, child) => overview(child)),
        ...overrides,
      ],
      child: MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home:
            home ??
            (currentChild == null
                ? const ReviewHubScreen(childId: 'child', familyId: 'family')
                : ValueListenableBuilder<String>(
                    valueListenable: currentChild,
                    builder: (_, child, _) =>
                        ReviewHubScreen(childId: child, familyId: 'family'),
                  )),
      ),
    ),
  );
  if (settle) await tester.pumpAndSettle();
}
