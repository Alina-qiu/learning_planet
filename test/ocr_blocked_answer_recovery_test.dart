import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/wrong_questions/presentation/image_drafts_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:learning_planet/core/offline/offline_media_store.dart';
import 'package:learning_planet/core/offline/offline_store.dart';
import 'package:learning_planet/features/wrong_questions/data/offline_question_media_repository.dart';
import 'package:learning_planet/features/wrong_questions/data/question_media_repository.dart';
import 'package:learning_planet/features/wrong_questions/presentation/ocr_answer_repair_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'ocr_management_test.dart' show FakeMedia, fixture;

class _Remote extends FakeMedia implements GuardedQuestionMediaRepository {
  Object rejection = const PostgrestException(
    message: '答案不能为空或超过500字',
    code: 'P0001',
  );
  final calls = <String>[];
  final saved = <String, List<String>>{};
  bool loseReply = false;

  @override
  Future<void> saveGuarded(
    String childId,
    String draftId,
    Uint8List original,
    Uint8List processed,
    Map<String, dynamic>? recognition,
    Map<String, dynamic> config,
    Future<void> Function() guard, {
    OcrAnswerRepair? answerRepair,
  }) async {
    await guard();
    calls.add(draftId);
    if (answerRepair == null) throw rejection;
    expect(answerRepair.family, 'home');
    final existing = saved.putIfAbsent(draftId, () => answerRepair.answers);
    expect(existing, answerRepair.answers);
    expect(hasOversizedGradingAnswer(config), isTrue);
    if (loseReply) {
      loseReply = false;
      throw const SocketException('test reply lost');
    }
  }
}

void main() {
  late OfflineStore store;
  late OfflineQuestionMediaRepository repo;
  late _Remote remote;
  String? owner, elevated;
  final long = List.filled(501, '文').join();
  final image = fixture();
  final raw = <String, dynamic>{'text': '识别前的原始题目内容'};
  final corrected = <String, dynamic>{
    'prompt': '校对后的题面',
    'options': '',
    'annotation': '批注',
    'answer': '图片作答',
  };
  Map<String, dynamic> config(String answer, {bool child = false}) => {
    'kind': 'question',
    'subject': 'chinese',
    'prompt': '校对后的题面',
    'answers': [answer],
    'ocr_confirmed': true,
    'ocr_corrections': corrected,
    'ocr_field_confirmations': ['prompt', 'annotation', 'answer'],
    if (child) 'requires_parent_review': true,
  };
  Future<void> seed(String id, String answer, {bool child = false}) async {
    final data = {
      'config': config(answer, child: child),
      'recognition': raw,
      'consent': true,
      'requires_parent_review': child,
      'import_index': 2,
      'import_count': 3,
    };
    await store.writeImageDraft(
      'owner',
      'kid',
      'home',
      id,
      data,
      image,
      image,
      queue: true,
    );
    await store.updateImageDraftState(
      'owner',
      id,
      'blocked',
      error: '旧版本的通用上传错误',
    );
  }

  Future<void> queue(
    List<String> answers, {
    String id = 'bad',
    void Function()? guard,
  }) => repo.queueAnswerRepair(
    'kid',
    'home',
    id,
    answers,
    checkPage: guard ?? () {},
  );
  setUp(() {
    owner = 'owner';
    elevated = 'home';
    store = OfflineStore(NativeDatabase.memory());
    remote = _Remote();
    repo = OfflineQuestionMediaRepository(
      store: store,
      live: remote,
      accountId: () => owner,
      parentFamily: () => elevated,
      autoSync: false,
    );
  });
  tearDown(() async {
    await repo.dispose();
    await store.close();
  });

  test(
    'legacy generic block verifies only the selected upload and keeps ordered images and corrections',
    () async {
      await seed('bad', long);
      await seed('other', long);
      final list = await repo.drafts('kid', 'home');
      expect(list.first['longest_blocked_answer'], 501);
      final row = await repo.prepareAnswerRepair('kid', 'home', 'bad');
      expect(remote.calls, ['bad']);
      expect(row['stage'], 'answer_repair');
      expect(row['original'], image);
      expect(row['processed'], image);
      expect(row['metadata']['config'], config(long));
      expect(row['metadata']['recognition'], raw);
      expect(row['metadata']['import_index'], 2);
      await repo.prepareAnswerRepair('kid', 'home', 'bad');
      expect(remote.calls, ['bad']);
      await expectLater(queue([long]), throwsStateError);
      await expectLater(
        queue(['改短'], guard: () => throw StateError('expired')),
        throwsStateError,
      );
      expect(
        (await store.imageDraft('owner', 'bad'))!['stage'],
        'answer_repair',
      );
      await queue([' 新答案 ']);
      final queued = (await store.imageDraft('owner', 'bad'))!;
      expect(queued['metadata']['config'], config(long));
      expect(queued['metadata']['repair_answers'], ['新答案']);
      await expectLater(queue(['其他答案']), throwsStateError);
      remote.loseReply = true;
      await repo.synchronize(draftId: 'bad');
      expect((await store.imageDraft('owner', 'bad'))!['stage'], 'retry');
      await repo.synchronize(retryBlocked: true, draftId: 'bad');
      expect(await store.imageDraft('owner', 'bad'), isNull);
      expect(remote.saved, {
        'bad': ['新答案'],
      });
      expect((await store.imageDraft('owner', 'other'))!['stage'], 'blocked');
    },
  );

  test(
    'scope, parent mode, nearby validation errors and shorter keys cannot enter recovery',
    () async {
      await seed('bad', long);
      await seed('child', long, child: true);
      await seed('ok', List.filled(500, '𠮷').join());
      elevated = null;
      await expectLater(
        repo.prepareAnswerRepair('kid', 'home', 'bad'),
        throwsStateError,
      );
      elevated = 'other';
      await expectLater(
        repo.prepareAnswerRepair('kid', 'home', 'bad'),
        throwsStateError,
      );
      elevated = 'home';
      owner = 'other';
      await expectLater(
        repo.prepareAnswerRepair('kid', 'home', 'bad'),
        throwsStateError,
      );
      owner = 'owner';
      for (final id in ['child', 'ok']) {
        await expectLater(
          repo.prepareAnswerRepair('kid', 'home', id),
          throwsStateError,
        );
      }
      await expectLater(
        repo.prepareAnswerRepair('sibling', 'home', 'bad'),
        throwsStateError,
      );
      expect(remote.calls, isEmpty);
      remote.rejection = const PostgrestException(
        message: '无效图片',
        code: 'P0001',
      );
      await expectLater(
        repo.prepareAnswerRepair('kid', 'home', 'bad'),
        throwsStateError,
      );
      expect((await store.imageDraft('owner', 'bad'))!['stage'], 'blocked');
      await expectLater(queue(['新答案']), throwsStateError);
      remote.rejection = const PostgrestException(
        message: '答案不能为空或超过500字',
        code: '42501',
      );
      await expectLater(
        repo.prepareAnswerRepair('kid', 'home', 'bad'),
        throwsStateError,
      );
      expect(
        (await store.imageDraft('owner', 'bad'))!['stage'],
        'needs_authorization',
      );
    },
  );

  testWidgets(
    'parent can inspect original fields and change the key independently',
    (tester) async {
      await seed('bad', long);
      final row = await repo.prepareAnswerRepair('kid', 'home', 'bad');
      await tester.pumpWidget(
        MaterialApp(
          home: OcrAnswerRepairScreen(
            row: row,
            onConfirm: (answers) => queue(answers),
          ),
        ),
      );
      await tester.tap(find.text('查看原图、处理图和已校对文字'));
      await tester.pumpAndSettle();
      expect(find.text('识别前的原始题目内容'), findsOneWidget);
      expect(find.text('图片作答'), findsOneWidget);
      await tester.tap(find.text('查看原图、处理图和已校对文字'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('确认更正标准答案'));
      await tester.tap(find.text('确认更正标准答案'));
      await tester.pumpAndSettle();
      expect(find.textContaining('每个最多500字'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '标准答案');
      await tester.ensureVisible(find.text('确认更正标准答案'));
      await tester.tap(find.text('确认更正标准答案'));
      await tester.pumpAndSettle();
      expect(
        (await store.imageDraft('owner', 'bad'))!['metadata']['repair_answers'],
        ['标准答案'],
      );
    },
  );
  testWidgets(
    'the authenticated draft list opens the legacy repair and masks it on a child switch',
    (tester) async {
      await seed('bad', long);
      final container = ProviderContainer(
        overrides: [
          questionMediaRepositoryProvider.overrideWithValue(repo),
          activeParentFamilyProvider.overrideWithValue('home'),
        ],
      );
      addTearDown(container.dispose);
      container.read(selectedChildIdProvider.notifier).state = 'kid';
      tester.view.physicalSize = const Size(650, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: ImageDraftsScreen(childId: 'kid', familyId: 'home'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('重新校对标准答案'));
      await tester.pumpAndSettle();
      expect(find.byType(OcrAnswerRepairScreen), findsOneWidget);
      expect(find.text('校对后的题面'), findsOneWidget);
      container.read(selectedChildIdProvider.notifier).state = 'sibling';
      await tester.pumpAndSettle();
      expect(find.byType(OcrAnswerRepairScreen), findsNothing);
      expect(find.text('校对后的题面'), findsNothing);
      expect(
        (await store.imageDraft('owner', 'bad'))!['stage'],
        'answer_repair',
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );
}
