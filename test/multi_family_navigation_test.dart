import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' hide Family;
import 'package:flutter_test/flutter_test.dart';
import 'package:learning_planet/app/app.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/auth_family/domain/auth_session.dart';
import 'package:learning_planet/features/auth_family/domain/family.dart';
import 'package:learning_planet/features/home/presentation/home_screen.dart';
import 'widget_test.dart'
    show FakeAuthRepository, FakeFamilyRepository, FakeTaskRepository;

class TrialFamilies extends FakeFamilyRepository {
  TrialFamilies() {
    families.addAll(const [
      Family(id: 'b', name: '乙家', timezone: 'UTC', children: []),
      Family(
        id: 'a',
        name: '甲家',
        timezone: 'UTC',
        children: [
          ChildProfile(id: 'kid-a', familyId: 'a', nickname: '星星', grade: 1),
        ],
      ),
    ]);
  }
  final attempts = <String>[];
  Completer<void>? verifyWait;
  Completer<List<Family>>? pendingDirectory;

  @override
  Future<List<Family>> loadFamilies() async {
    final pending = pendingDirectory;
    pendingDirectory = null;
    if (pending != null) {
      final updated = await pending.future;
      families
        ..clear()
        ..addAll(updated);
    }
    return List.unmodifiable(families);
  }

  @override
  Future<ParentPinVerification> verifyParentPin({
    required String familyId,
    required String pin,
  }) async {
    attempts.add(familyId);
    await verifyWait?.future;
    final correct = pin == (familyId == 'a' ? '1111' : '2222');
    return ParentPinVerification(
      verified: correct,
      remainingAttempts: 4,
      authorizedUntil: correct
          ? DateTime.now().add(const Duration(minutes: 5))
          : null,
    );
  }

  @override
  Future<void> createChild({
    required String familyId,
    required String nickname,
    required int grade,
    Map<String, String> textbookLabels = const {},
    String avatarKey = 'star',
  }) async {
    final i = families.indexWhere((f) => f.id == familyId);
    final f = families[i];
    families[i] = Family(
      id: f.id,
      name: f.name,
      timezone: f.timezone,
      children: [
        ...f.children,
        ChildProfile(
          id: 'kid-b',
          familyId: f.id,
          nickname: nickname,
          grade: grade,
        ),
      ],
    );
  }
}

Future<void> tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<TrialFamilies> mount(
  WidgetTester tester, [
  TrialFamilies? existing,
]) async {
  final repository = existing ?? TrialFamilies();
  await tester.pumpWidget(
    LearningPlanetApp(
      authRepository: FakeAuthRepository(const AuthSession(userId: 'parent')),
      familyRepository: repository,
      taskRepository: FakeTaskRepository(),
    ),
  );
  await tester.pumpAndSettle();
  return repository;
}

Future<void> chooseFamily(WidgetTester tester, String name) async {
  await tap(tester, find.byTooltip('更多'));
  await tap(tester, find.text('家庭与孩子'));
  expect(find.text('选择要管理的家庭'), findsOneWidget);
  await tap(
    tester,
    find.descendant(of: find.byType(SimpleDialog), matching: find.text(name)),
  );
}

Future<void> verify(WidgetTester tester, String pin) async {
  await tester.enterText(find.byType(TextField), pin);
  await tap(tester, find.text('验证'));
}

void main() {
  const invited = Family(
    id: 'invited',
    name: '丙家',
    timezone: 'UTC',
    children: [
      ChildProfile(id: 'kid-c', familyId: 'invited', nickname: '星星', grade: 1),
    ],
  );
  testWidgets('首页检查邀请后保留原孩子和家长权限，可以手动切换到新家庭', (tester) async {
    final repository = await mount(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HomeScreen)),
    );
    await chooseFamily(tester, '甲家');
    await verify(tester, '1111');
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    final pending = repository.pendingDirectory = Completer<List<Family>>();
    await tap(tester, find.byTooltip('更多'));
    await tap(tester, find.text('检查家庭邀请'));
    pending.complete([invited, ...repository.families]);
    await tester.pumpAndSettle();
    expect(find.text('已加入 1 个家庭，家庭列表已更新。'), findsOneWidget);
    expect(
      tester.widget<HomeScreen>(find.byType(HomeScreen)).selectedChildId,
      'kid-a',
    );
    expect(container.read(activeParentFamilyProvider), 'a');
    await tap(tester, find.byTooltip('切换孩子'));
    await tap(tester, find.text('星星 · 丙家'));
    expect(
      tester.widget<HomeScreen>(find.byType(HomeScreen)).selectedChildId,
      'kid-c',
    );
    expect(container.read(activeParentFamilyProvider), isNull);
  });

  testWidgets('创建家庭页离线检查保留输入，重新联网后可直接加入首个家庭', (tester) async {
    final repository = await mount(tester, TrialFamilies()..families.clear());
    final field = find.widgetWithText(TextFormField, '家庭名称');
    await tester.enterText(field, '尚未提交');
    FocusManager.instance.primaryFocus?.unfocus();
    final failed = repository.pendingDirectory = Completer<List<Family>>();
    await tap(tester, find.text('检查家庭邀请'));
    expect(find.text('正在检查邀请…'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '创建并开始'))
          .onPressed,
      isNull,
    );
    failed.completeError(const SocketException('offline'));
    await tester.pumpAndSettle();
    expect(find.text('暂时无法检查家庭邀请，请联网后重试。'), findsOneWidget);
    expect(find.text('尚未提交'), findsOneWidget);
    final retry = repository.pendingDirectory = Completer<List<Family>>();
    await tap(tester, find.text('检查家庭邀请'));
    retry.complete([invited]);
    await tester.pumpAndSettle();
    expect(
      tester.widget<HomeScreen>(find.byType(HomeScreen)).selectedChildId,
      'kid-c',
    );
    expect(repository.createdFamilyName, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('管理员独立验证空家庭，添加首个孩子后按家庭区分同名孩子', (tester) async {
    final repository = await mount(tester);
    await chooseFamily(tester, '甲家');
    await verify(tester, '1111');
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('家长模式'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await chooseFamily(tester, '乙家');
    await verify(tester, '1111');
    expect(find.textContaining('PIN 错误'), findsOneWidget);
    expect(find.text('添加孩子'), findsNothing);
    expect(find.text('家长模式'), findsNothing);
    await chooseFamily(tester, '乙家');
    await verify(tester, '2222');
    expect(find.text('乙家'), findsOneWidget);
    expect(find.text('甲家'), findsNothing);
    expect(repository.attempts, ['a', 'b', 'b']);
    await tap(tester, find.text('添加孩子'));
    await tester.enterText(find.widgetWithText(TextFormField, '孩子昵称'), '星星');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    for (var i = 0; i < 4 && find.byType(SnackBar).evaluate().isNotEmpty; i++) {
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    }
    expect(find.byType(SnackBar), findsNothing);
    await tap(tester, find.widgetWithText(FilledButton, '保存'));
    expect(repository.families.first.children.single.id, 'kid-b');
    await tester.pageBack();
    await tester.pumpAndSettle();
    HomeScreen home() => tester.widget<HomeScreen>(find.byType(HomeScreen));
    expect(home().selectedChildId, 'kid-a');
    expect(find.text('家长模式'), findsNothing);
    await tap(tester, find.byTooltip('切换孩子'));
    expect(find.text('星星 · 甲家'), findsOneWidget);
    await tap(tester, find.text('星星 · 乙家'));
    expect(home().selectedChildId, 'kid-b');
    expect(find.text('乙家'), findsOneWidget);
    expect(find.text('甲家'), findsNothing);
    expect(find.text('家长模式'), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets('待验证期间失去所选家庭权限，迟到的 PIN 回执无法打开旧家庭', (tester) async {
    final repository = await mount(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HomeScreen)),
    );
    await chooseFamily(tester, '乙家');
    repository.verifyWait = Completer();
    await verify(tester, '2222');
    repository.families.removeWhere((f) => f.id == 'b');
    container.invalidate(familiesProvider);
    await tester.pumpAndSettle();
    repository.verifyWait!.complete();
    await tester.pumpAndSettle();
    expect(find.text('添加孩子'), findsNothing);
    expect(container.read(activeParentFamilyProvider), isNull);
    expect(
      tester.widget<HomeScreen>(find.byType(HomeScreen)).selectedChildId,
      'kid-a',
    );
    expect(tester.takeException(), isNull);
  });
  testWidgets('已打开的管理页只显示它绑定的家庭，家长授权换到另一家庭时锁定', (tester) async {
    await mount(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HomeScreen)),
    );
    await chooseFamily(tester, '乙家');
    await verify(tester, '2222');
    expect(find.text('添加孩子'), findsOneWidget);
    container.read(parentFamilyIdProvider.notifier).state = 'a';
    await tester.pumpAndSettle();
    expect(find.textContaining('家长授权已到期'), findsOneWidget);
    expect(find.text('甲家'), findsNothing);
    expect(find.text('乙家'), findsNothing);
    expect(find.text('添加孩子'), findsNothing);
  });
}
