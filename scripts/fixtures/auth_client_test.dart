// Real GoTrue sessions and SMTP-delivered OTPs. Run through scripts/test_auth.mjs.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:learning_planet/core/offline/offline_store.dart';
import 'package:learning_planet/core/security/encrypted_database.dart';
import 'package:learning_planet/features/auth_family/data/auth_repository.dart';
import 'package:learning_planet/features/auth_family/data/email_otp.dart';
import 'package:learning_planet/features/auth_family/data/family_repository.dart';
import 'package:learning_planet/features/tasks/data/offline_task_repository.dart';
import 'package:learning_planet/features/tasks/data/task_repository.dart';
import 'package:learning_planet/features/tasks/data/task_sync_remote.dart';
import 'package:learning_planet/features/tasks/domain/task.dart';
import 'package:learning_planet/features/tasks/domain/task_sync_state.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../test/support/task_push.dart' show Secrets;

class _DeviceNetwork extends http.BaseClient {
  final _http = http.Client();
  bool online = true;
  int denied = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (!online) {
      denied++;
      throw const SocketException('Fixture device offline');
    }
    return _http.send(request);
  }

  @override
  void close() => _http.close();
}

typedef _Household = ({
  String email,
  String owner,
  String family,
  String child,
  String task,
  String session,
  List<String> commandIds,
  int reward,
});

class _HeldWalletRead extends OfflineStore {
  _HeldWalletRead() : super(NativeDatabase.memory());

  final started = Completer<void>();
  final release = Completer<void>();
  bool holdNextRead = false;

  @override
  Future<Map<String, dynamic>?> readTaskSummary(
    String owner,
    String childId,
  ) async {
    final summary = await super.readTaskSummary(owner, childId);
    if (holdNextRead) {
      holdNextRead = false;
      started.complete();
      await release.future;
    }
    return summary;
  }
}

class HoldVerification extends http.BaseClient {
  final inner = http.Client();
  final received = Completer<void>(), release = Completer<void>();
  bool hold = true;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await inner.send(request);
    if (hold && request.url.path.endsWith('/verify')) {
      hold = false;
      final body = await response.stream.toBytes();
      received.complete();
      await release.future;
      return http.StreamedResponse(
        Stream.value(body),
        response.statusCode,
        headers: response.headers,
        request: request,
      );
    }
    return response;
  }

  @override
  void close() => inner.close();
}

void main() {
  final raw = Platform.environment['LP_AUTH_CONFIG'];
  if (raw == null) throw StateError('Run node scripts/test_auth.mjs');
  final config = jsonDecode(raw) as Map<String, dynamic>;
  final url = config['url'] as String, key = config['anon'] as String;
  final uri = Uri.parse(url);
  if (uri.scheme != 'http' || uri.host != '127.0.0.1') {
    throw StateError('Local fixture required');
  }
  const uuid = Uuid();
  final clients = <SupabaseClient>[];
  final repositories = <SupabaseAuthRepository>[];
  String email() => 'parent-${uuid.v4()}@example.test';
  EmailOtpTransport transport([http.Client? network]) => EmailOtpTransport(
    () => GoTrueClient(
      url: '$url/auth/v1',
      headers: {'apikey': key},
      autoRefreshToken: false,
      flowType: AuthFlowType.implicit,
      httpClient: network,
    ),
  );
  ({SupabaseClient client, SupabaseAuthRepository repository}) account({
    http.Client? network,
    http.Client? sdkNetwork,
    Duration wait = const Duration(seconds: 20),
  }) {
    final client = SupabaseClient(
      url,
      key,
      httpClient: sdkNetwork,
      authOptions: const AuthClientOptions(autoRefreshToken: false),
    );
    final repository = SupabaseAuthRepository(
      client,
      emailOtp: transport(network),
      loginWait: wait,
    );
    clients.add(client);
    repositories.add(repository);
    return (client: client, repository: repository);
  }

  Future<Map<String, dynamic>> mail(String address) async {
    final response = await http.get(
      Uri.parse(
        '$url/__test/mail',
      ).replace(queryParameters: {'email': address}),
      headers: {'x-test-mailbox-key': config['mailboxKey'] as String},
    );
    expect(response.statusCode, 200);
    return jsonDecode(response.body) as Map<String, dynamic>;
  }

  Future<void> login(SupabaseAuthRepository repository, String address) async {
    await repository.sendEmailOtp(address);
    final code = (await mail(address))['code'] as String;
    await repository.verifyEmailOtp(address, code, isCurrent: () => true);
  }

  Map<String, dynamic> claims(Session session) =>
      jsonDecode(
            utf8.decode(
              base64Url.decode(
                base64Url.normalize(session.accessToken.split('.')[1]),
              ),
            ),
          )
          as Map<String, dynamic>;
  Future<String> family(SupabaseClient client) async {
    final families = SupabaseFamilyRepository(client);
    await families.createFamilyWithChild(
      familyName: '真实登录家庭',
      timezone: 'Asia/Shanghai',
      childNickname: '小星',
      grade: 2,
    );
    return (await families.loadFamilies()).single.id;
  }

  Future<void> inviteParent(
    SupabaseClient owner,
    String familyId,
    SupabaseClient member,
  ) async {
    final families = SupabaseFamilyRepository(owner);
    await families.setParentPin(familyId: familyId, pin: '2468');
    expect(
      (await families.verifyParentPin(
        familyId: familyId,
        pin: '2468',
      )).verified,
      isTrue,
    );
    await families.inviteParent(
      familyId: familyId,
      email: member.auth.currentUser!.email!,
    );
  }

  tearDown(() async {
    for (final repository in repositories.reversed) {
      await repository.dispose();
    }
    for (final client in clients.reversed) {
      await client.dispose();
    }
    repositories.clear();
    clients.clear();
  });

  test(
    'real signup sends the project eight-digit template, throttles resend and rejects wrong/reused OTPs',
    () async {
      final user = account(), address = email();
      await user.repository.sendEmailOtp('  ${address.toUpperCase()}  ');
      expect(user.repository.currentSession, isNull);
      final message = await mail(address), code = message['code'] as String;
      expect(code, matches(r'^\d{8}$'));
      expect(message['html'], contains('登录学习星球'));
      expect(message['count'], 1);
      await expectLater(
        user.repository.sendEmailOtp(address),
        throwsA(isA<AuthException>()),
      );
      expect((await mail(address))['count'], 1);
      final wrong = '${code[0] == '0' ? '1' : '0'}${code.substring(1)}';
      await expectLater(
        user.repository.verifyEmailOtp(address, wrong, isCurrent: () => true),
        throwsA(isA<AuthException>()),
      );
      expect(user.repository.currentSession, isNull);
      await user.repository.verifyEmailOtp(
        address,
        code,
        isCurrent: () => true,
      );
      final session = user.client.auth.currentSession!;
      expect(user.repository.currentSession!.email, address);
      expect(claims(session)['session_id'], isA<String>());
      expect(claims(session)['sub'], user.repository.currentSession!.userId);
      expect((await user.client.auth.getUser()).user!.id, session.user.id);
      await expectLater(
        transport().verify(address, code),
        throwsA(isA<AuthException>()),
      );
    },
  );

  test(
    'token refresh keeps the same PIN session, another login has no PIN, and logout revokes only its own session',
    () async {
      final user = account(), peer = account(), address = email();
      await login(user.repository, address);
      final id = await family(user.client),
          families = SupabaseFamilyRepository(user.client);
      await families.setParentPin(familyId: id, pin: '2468');
      expect(
        (await families.verifyParentPin(familyId: id, pin: '2468')).verified,
        isTrue,
      );
      final before = user.client.auth.currentSession!;
      await user.client.auth.refreshSession();
      final refreshed = user.client.auth.currentSession!;
      expect(claims(refreshed)['session_id'], claims(before)['session_id']);
      expect(refreshed.refreshToken, isNot(before.refreshToken));
      await families.createChild(familyId: id, nickname: '刷新后', grade: 2);
      // A confirmed account uses the project's magic-link OTP template on subsequent sign-in.
      await login(peer.repository, address);
      expect(
        peer.repository.currentSession!.userId,
        user.repository.currentSession!.userId,
      );
      expect(
        claims(peer.client.auth.currentSession!)['session_id'],
        isNot(claims(refreshed)['session_id']),
      );
      await expectLater(
        SupabaseFamilyRepository(
          peer.client,
        ).createChild(familyId: id, nickname: '禁止', grade: 2),
        throwsA(
          isA<PostgrestException>().having((e) => e.code, 'code', '42501'),
        ),
      );
      await user.repository.signOut();
      expect(user.repository.currentSession, isNull);
      final replay = SupabaseClient(
        url,
        key,
        accessToken: () async => refreshed.accessToken,
      );
      clients.add(replay);
      await expectLater(
        replay.rpc<dynamic>(
          'family_time_settings',
          params: {'target_family_id': id},
        ),
        throwsA(
          isA<PostgrestException>().having((e) => e.code, 'code', '42501'),
        ),
      );
      int status = 200;
      for (var attempt = 0; attempt < 20 && status == 200; attempt++) {
        final response = await http.post(
          Uri.parse('$url/auth/v1/token?grant_type=refresh_token'),
          headers: {'apikey': key, 'Content-Type': 'application/json'},
          body: jsonEncode({'refresh_token': refreshed.refreshToken}),
        );
        status = response.statusCode;
        if (status == 200) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
      expect(status, anyOf(400, 401));
      expect((await peer.client.auth.getUser()).user!.email, address);
    },
  );

  test(
    'separate real Auth users cannot read or modify another family',
    () async {
      final first = account(), second = account();
      await login(first.repository, email());
      await login(second.repository, email());
      final familyId = await family(first.client);
      final childId = (await SupabaseFamilyRepository(
        first.client,
      ).loadFamilies()).single.children.single.id;
      expect(
        await SupabaseFamilyRepository(second.client).loadFamilies(),
        isEmpty,
      );
      final secondFamily = await family(second.client);
      expect(
        await second.client.from('children').select().eq('id', childId),
        isEmpty,
      );
      await expectLater(
        second.client.rpc<dynamic>(
          'family_time_settings',
          params: {'target_family_id': familyId},
        ),
        throwsA(
          isA<PostgrestException>().having((e) => e.code, 'code', '42501'),
        ),
      );
      expect(
        first.repository.currentSession!.userId,
        isNot(second.repository.currentSession!.userId),
      );
      await inviteParent(first.client, familyId, second.client);
      final joined = await SupabaseFamilyRepository(
        second.client,
      ).loadFamilies();
      expect(joined.map((f) => f.id), [secondFamily, familyId]);
      expect(joined.last.children.single.id, childId);
    },
  );

  test(
    'a shared device rejects the previous parent’s queued start and awards the child once after an explicit completion',
    () async {
      final owner = account();
      final member = account();
      final device = account().client;
      await login(owner.repository, email());
      await login(member.repository, email());
      final familyId = await family(owner.client);
      await inviteParent(owner.client, familyId, member.client);
      final sharedFamily = (await SupabaseFamilyRepository(
        member.client,
      ).loadFamilies()).single;
      expect(sharedFamily.id, familyId);
      final child = sharedFamily.children.single.id;
      final today = await owner.client.rpc<String>(
        'family_today',
        params: {'target_child_id': child},
      );
      final ownerTasks = SupabaseTaskRepository(owner.client);
      await ownerTasks.createOneTimeTask(
        childId: child,
        title: '共享设备阅读',
        dueDate: DateTime.parse(today),
        coinReward: 12,
        xpReward: 17,
      );
      final task = (await ownerTasks.loadTasks(child)).single;
      final memberTasks = SupabaseTaskRepository(member.client);
      final memberId = member.client.auth.currentUser!.id;
      final ownerId = owner.client.auth.currentUser!.id;
      final store = _HeldWalletRead();
      final offline = OfflineTaskRepository(
        store: store,
        remote: SupabaseTaskSyncRemote(device),
        live: SupabaseTaskRepository(device),
        accountId: () => device.auth.currentUser?.id,
        autoSync: false,
      )..setForeground(false);
      final changes = device.auth.onAuthStateChange.listen(
        (_) => offline.scopeChanged(),
      );
      Future<void> restore(Session session) async {
        await device.auth.recoverSession(jsonEncode(session.toJson()));
        offline.scopeChanged();
        expect(device.auth.currentUser!.id, session.user.id);
      }

      Future<List<Map<String, dynamic>>> ledger() => member.client
          .from('ledger_entries')
          .select('asset_type,amount')
          .eq('source_id', task.id);

      try {
        // Both parents have legitimately cached the same task on this device.
        await restore(member.client.auth.currentSession!);
        expect((await offline.loadTasks(child)).single.id, task.id);
        await restore(owner.client.auth.currentSession!);
        expect(
          (await offline.loadTasks(child)).single.status,
          TaskStatus.ready,
        );

        // Keep a wallet read inside the SQLite transaction so the earlier tap
        // reaches the outbox only after the next parent has signed in.
        final accountChanged = throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('登录账号已变化'),
          ),
        );
        store.holdNextRead = true;
        final interruptedRead = expectLater(
          offline.loadWallet(child),
          accountChanged,
        );
        await store.started.future.timeout(const Duration(seconds: 5));
        final rejectedStart = expectLater(
          offline.start(task.id),
          accountChanged,
        );
        await device.auth.signOut(scope: SignOutScope.local);
        expect(device.auth.currentSession, isNull);
        offline.scopeChanged();
        await restore(member.client.auth.currentSession!);
        final incomingSync = offline.synchronize(child);
        store.release.complete();
        await interruptedRead;
        await rejectedStart;
        await incomingSync;

        expect(
          (await memberTasks.loadTasks(child)).single.status,
          TaskStatus.ready,
        );
        expect(await store.commands(ownerId), isEmpty);
        expect(await store.commands(memberId), isEmpty);
        expect(await ledger(), isEmpty);

        await offline.start(task.id);
        await offline.complete(task.id);
        final queued = await store.commands(memberId);
        expect(queued.map((row) => row['command']['kind']), [
          'start',
          'complete',
        ]);
        expect(await store.commands(ownerId), isEmpty);
        await offline.synchronize(child);
        await offline.synchronize(child);
        expect(await store.commands(memberId), isEmpty);
        expect(
          (await memberTasks.loadTasks(child)).single.status,
          TaskStatus.completed,
        );
        expect(
          await ledger(),
          unorderedEquals([
            {'asset_type': 'coin', 'amount': 12},
            {'asset_type': 'xp', 'amount': 17},
          ]),
        );
      } finally {
        if (!store.release.isCompleted) store.release.complete();
        await changes.cancel();
        await offline.dispose();
        await store.close();
      }
    },
  );

  test(
    'offline logout keeps each family’s encrypted outbox until its own fresh OTP login automatically settles it once',
    () async {
      final network = _DeviceNetwork();
      final device = account(sdkNetwork: network, network: network);
      final client = device.client;
      final live = SupabaseTaskRepository(client);
      final directory = await Directory.systemTemp.createTemp('lp-auth-queue-');
      final keys = Secrets();
      Future<OfflineStore> open() async =>
          OfflineStore(await EncryptedDatabase.open(directory, keys));
      var store = await open();
      OfflineTaskRepository repository() => OfflineTaskRepository(
        store: store,
        remote: SupabaseTaskSyncRemote(client),
        live: live,
        accountId: () => client.auth.currentUser?.id,
      );
      var tasks = repository();
      final changes = device.repository.watchSession().listen(
        (_) => tasks.scopeChanged(),
      );

      Future<List<String>> queued(String owner) async => [
        for (final row in await store.commands(owner))
          row['command_id'] as String,
      ];
      Future<_Household> queueAndLeave(String title, int reward) async {
        final address = email();
        await login(device.repository, address);
        final owner = client.auth.currentUser!.id;
        final session =
            claims(client.auth.currentSession!)['session_id'] as String;
        final familyId = await family(client);
        final families = SupabaseFamilyRepository(client);
        final child = (await families.loadFamilies()).single.children.single.id;
        await families.setParentPin(familyId: familyId, pin: '2468');
        expect(
          (await families.verifyParentPin(
            familyId: familyId,
            pin: '2468',
          )).verified,
          isTrue,
        );
        final today = await client.rpc<String>(
          'family_today',
          params: {'target_child_id': child},
        );
        await live.createOneTimeTask(
          childId: child,
          title: title,
          dueDate: DateTime.parse(today),
          coinReward: reward,
          xpReward: reward + 1,
        );
        final item = (await tasks.loadTasks(child)).single;
        final before = network.denied;
        network.online = false;
        await tasks.start(item.id);
        await tasks.complete(item.id);
        expect(
          (await tasks.loadTasks(child)).single.status,
          TaskStatus.completed,
        );
        final wallet = await tasks.loadWallet(child);
        expect([wallet.coins, wallet.xp], [0, 0]);
        final commands = await queued(owner);
        expect(commands.toSet(), hasLength(2));
        await device.repository.signOut();
        expect(device.repository.currentSession, isNull);
        expect(network.denied, greaterThan(before));
        expect(await queued(owner), commands);
        network.online = true;
        return (
          email: address,
          owner: owner,
          family: familyId,
          child: child,
          task: item.id,
          session: session,
          commandIds: commands,
          reward: reward,
        );
      }

      Future<void> resumeAndVerify(_Household own, _Household other) async {
        await login(device.repository, own.email);
        expect(client.auth.currentUser!.id, own.owner);
        expect(
          claims(client.auth.currentSession!)['session_id'],
          isNot(own.session),
        );
        final directory = await SupabaseFamilyRepository(client).loadFamilies();
        expect(directory.single.id, own.family);
        expect(directory.single.children.single.id, own.child);
        expect(
          await client.from('task_instances').select('id').eq('id', other.task),
          isEmpty,
        );
        final otherCommands = await queued(other.owner);
        expect(await queued(own.owner), own.commandIds);
        expect(
          (await live.loadTasks(own.child)).single.status,
          TaskStatus.ready,
        );
        Future<List<Map<String, dynamic>>> ledger() => client
            .from('ledger_entries')
            .select('id,asset_type,amount')
            .eq('source_id', own.task);
        expect(await ledger(), isEmpty);
        // Opening the cached task list triggers the same foreground refresh as the home screen.
        await tasks.loadTasks(own.child);
        Future<void> drained() async {
          while ((await queued(own.owner)).isNotEmpty) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        }

        await drained().timeout(const Duration(seconds: 25));
        expect(
          (await live.loadTasks(own.child)).single.status,
          TaskStatus.completed,
        );
        final entries = await ledger();
        expect(
          entries.map((r) => (r['asset_type'], r['amount'])),
          unorderedEquals([('coin', own.reward), ('xp', own.reward + 1)]),
        );
        final wallet = await live.loadWallet(own.child);
        expect([wallet.coins, wallet.xp], [own.reward, own.reward + 1]);
        // Observe a second automatic refresh before checking ledger identity again.
        final refreshed = tasks.changes.firstWhere(
          (s) => s.phase == TaskSyncPhase.synced,
        );
        tasks.setForeground(false);
        tasks.setForeground(true);
        await refreshed.timeout(const Duration(seconds: 15));
        expect(
          (await ledger()).map((r) => r['id']),
          unorderedEquals(entries.map((r) => r['id'])),
        );
        expect(await queued(other.owner), otherCommands);
        await device.repository.signOut();
      }

      try {
        final a = await queueAndLeave('auth-relogin-scope-A', 11);
        await tasks.dispose();
        await store.close();
        final disk = File('${directory.path}/${EncryptedDatabase.fileName}');
        final content = latin1.decode(await disk.readAsBytes());
        expect(content.startsWith('SQLite format 3'), isFalse);
        expect(content, isNot(contains(a.commandIds.first)));
        store = await open();
        tasks = repository();
        expect(await queued(a.owner), a.commandIds);
        final b = await queueAndLeave('auth-relogin-scope-B', 17);
        expect(b.family, isNot(a.family));
        expect(b.owner, isNot(a.owner));
        expect(await queued(a.owner), a.commandIds);
        await resumeAndVerify(a, b);
        expect(await queued(b.owner), b.commandIds);
        await resumeAndVerify(b, a);
        expect(await queued(a.owner), isEmpty);
        expect(await queued(b.owner), isEmpty);
      } finally {
        await changes.cancel();
        await tasks.dispose();
        await store.close();
        await directory.delete(recursive: true);
        network.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'a genuinely issued persisted session restores the same family and refreshes through Auth',
    () async {
      final first = account();
      await login(first.repository, email());
      final id = await family(first.client),
          saved = first.client.auth.currentSession!;
      final restored = account();
      await restored.client.auth.recoverSession(jsonEncode(saved.toJson()));
      expect(
        restored.repository.currentSession!.userId,
        first.repository.currentSession!.userId,
      );
      await restored.client.auth.refreshSession();
      expect(
        claims(restored.client.auth.currentSession!)['session_id'],
        claims(saved)['session_id'],
      );
      expect(
        (await SupabaseFamilyRepository(
          restored.client,
        ).loadFamilies()).single.id,
        id,
      );
    },
  );

  test(
    'a late successful real OTP verification cannot log in after the app has timed out',
    () async {
      final hold = HoldVerification();
      final user = account(
        network: hold,
        wait: const Duration(milliseconds: 300),
      );
      final address = email();
      try {
        // Only verification has a deliberately short deadline; signup/mail delivery uses its normal one.
        await account().repository.sendEmailOtp(address);
        final code = (await mail(address))['code'] as String;
        final result = user.repository.verifyEmailOtp(
          address,
          code,
          isCurrent: () => true,
        );
        final rejected = expectLater(result, throwsA(isA<TimeoutException>()));
        await hold.received.future.timeout(const Duration(seconds: 10));
        await rejected;
        expect(user.repository.currentSession, isNull);
        hold.release.complete();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(user.repository.currentSession, isNull);
        // The server consumed that OTP; retrying it through a new SDK request is rejected.
        await expectLater(
          transport().verify(address, code),
          throwsA(isA<AuthException>()),
        );
      } finally {
        if (!hold.release.isCompleted) hold.release.complete();
        hold.close();
      }
    },
  );
}
