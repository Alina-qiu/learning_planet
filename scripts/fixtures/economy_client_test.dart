// Actual Auth + PostgreSQL through PostgREST. No direct SQL or injected sessions.
import 'dart:convert';
import 'dart:io';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:learning_planet/core/offline/offline_store.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/auth_family/data/auth_repository.dart';
import 'package:learning_planet/features/auth_family/data/email_otp.dart';
import 'package:learning_planet/features/auth_family/data/family_repository.dart';
import 'package:learning_planet/features/economy/data/economy_commands.dart';
import 'package:learning_planet/features/economy/data/economy_repository.dart';
import 'package:learning_planet/features/economy/presentation/redemption_ledger_screen.dart';
import 'package:learning_planet/features/wrong_questions/data/review_repository.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

class EconomyNetwork extends http.BaseClient {
  final inner = http.Client();
  bool offline = false, loseCommandReply = false;
  Future<void> Function()? afterWalletRead;
  int lost = 0;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (offline) throw const SocketException('Simulated unreachable backend');
    final response = await inner.send(request);
    if (response.statusCode == 200 &&
        const {
          'wallet_overview',
          'economy_snapshot',
        }.contains(request.url.pathSegments.last)) {
      final interleave = afterWalletRead;
      afterWalletRead = null;
      await interleave?.call();
    }
    if (loseCommandReply &&
        response.statusCode == 200 &&
        request.url.path.endsWith('/resolve_economy_command')) {
      loseCommandReply = false;
      lost++;
      await response.stream.drain<void>();
      throw http.ClientException(
        'Injected reply loss after successful server commit',
      );
    }
    return response;
  }

  @override
  void close() => inner.close();
}

void main() {
  final raw = Platform.environment['LP_ECONOMY_CONFIG'];
  if (raw == null) {
    throw StateError('Run node scripts/test_economy_integration.mjs');
  }
  final config = jsonDecode(raw) as Map<String, dynamic>;
  final url = config['url'] as String, key = config['anon'] as String;
  final uri = Uri.parse(url);
  if (uri.scheme != 'http' || uri.host != '127.0.0.1') {
    throw StateError('Disposable loopback backend required');
  }
  const uuid = Uuid();

  Future<({SupabaseClient client, EconomyNetwork network})> account() async {
    final network = EconomyNetwork();
    final client = SupabaseClient(
      url,
      key,
      httpClient: network,
      authOptions: const AuthClientOptions(autoRefreshToken: false),
    );
    final auth = SupabaseAuthRepository(
      client,
      emailOtp: EmailOtpTransport(
        () => GoTrueClient(
          url: '$url/auth/v1',
          headers: {'apikey': key},
          autoRefreshToken: false,
          flowType: AuthFlowType.implicit,
        ),
      ),
    );
    addTearDown(() async {
      await auth.dispose();
      await client.dispose();
      network.close();
    });
    final email = 'economy-${uuid.v4()}@example.test';
    await auth.sendEmailOtp(email);
    final mail = await http.get(
      Uri.parse('$url/__test/mail').replace(queryParameters: {'email': email}),
      headers: {'x-test-mailbox-key': config['mailboxKey'] as String},
    );
    expect(mail.statusCode, 200);
    await auth.verifyEmailOtp(
      email,
      (jsonDecode(mail.body) as Map)['code'] as String,
      isCurrent: () => true,
    );
    return (client: client, network: network);
  }

  Future<({String family, String child, Map<String, dynamic> reward})> seed(
    SupabaseClient client, {
    String timezone = 'Asia/Shanghai',
  }) async {
    final families = SupabaseFamilyRepository(client);
    await families.createFamilyWithChild(
      familyName: '兑换验证家庭',
      timezone: timezone,
      childNickname: '小星',
      grade: 2,
    );
    final family = (await families.loadFamilies()).single;
    final child = family.children.single.id;
    await families.setParentPin(familyId: family.id, pin: '2468');
    expect(
      (await families.verifyParentPin(
        familyId: family.id,
        pin: '2468',
      )).verified,
      true,
    );
    final economy = SupabaseEconomyRepository(client);
    await economy.adjust(child, {
      'coins': 300,
      'xp_amount': 0,
      'reason': '本机兑换流程验证',
      'command_id': uuid.v4(),
    });
    await economy.saveReward(family.id, {
      'title': '家庭电影',
      'cost': 120,
      'rules': '周末一起观看',
      'stock_total': 2,
    });
    final view = await economy.load(child, family.id);
    expect(view['overview']['coin_balance'], 300);
    return (
      family: family.id,
      child: child,
      reward: Map<String, dynamic>.from(
        (view['rewards'] as List).single as Map,
      ),
    );
  }

  test(
    'a concurrent redemption never mixes a previous balance with a new claim or ledger entry',
    () async {
      final user = await account(), scope = await seed(user.client);
      final store = OfflineStore(NativeDatabase.memory());
      addTearDown(store.close);
      final reader = SupabaseEconomyRepository(user.client, store: store);
      final writer = SupabaseEconomyRepository(user.client);
      user.network.afterWalletRead = () => writer.request(
        scope.child,
        scope.reward['id'] as String,
        uuid.v4(),
        scope.reward['version'] as int,
      );
      final before = await reader.load(scope.child, scope.family);
      void expectBefore(Map<String, dynamic> data) {
        expect(data['overview']['coin_balance'], 300);
        expect(data['overview']['frozen_balance'], 0);
        expect(data['redemptions'], isEmpty);
        expect((data['rewards'] as List).single['stock_available'], 2);
        expect(
          (data['ledger'] as List).where(
            (r) => r['source_type'] == 'redemption_freeze',
          ),
          isEmpty,
        );
      }

      expectBefore(before);
      user.network.offline = true;
      expectBefore(await reader.load(scope.child, scope.family));
      user.network.offline = false;
      final after = await reader.load(scope.child, scope.family);
      expect(after['overview']['coin_balance'], 180);
      expect(after['overview']['frozen_balance'], 120);
      expect((after['redemptions'] as List).single['status'], 'requested');
      expect((after['rewards'] as List).single['stock_available'], 1);
      expect(
        (after['ledger'] as List).where(
          (r) => r['source_type'] == 'redemption_freeze',
        ),
        hasLength(1),
      );
    },
  );

  Future<List<Map<String, dynamic>>> ledger(
    SupabaseClient client,
    String child,
  ) => client
      .from('ledger_entries')
      .select('id,source_type,amount,frozen_delta')
      .eq('child_id', child)
      .order('id');
  EconomyCommands commands(SupabaseClient client, OfflineStore store) =>
      EconomyCommands(
        store: store,
        remote: SupabaseEconomyCommandRemote(client),
        owner: () => client.auth.currentUser?.id,
        authorized: (_) => true,
        authorizationRevision: () => 1,
      );

  test(
    'real freeze reject approve and fulfillment preserve wallet and ledger with repeated fulfillment',
    () async {
      final user = await account(), scope = await seed(user.client);
      final store = OfflineStore(NativeDatabase.memory());
      addTearDown(store.close);
      final repository = SupabaseEconomyRepository(user.client, store: store);
      final requests = commands(user.client, store);
      Future<EconomyCommand> request() async {
        final value = await requests.prepare(
          scope.child,
          scope.family,
          {
            'kind': 'redeem',
            'reward_id': scope.reward['id'],
            'version': scope.reward['version'],
          },
          {'title': scope.reward['title'], 'cost': 120},
        );
        return requests.resolve(
          scope.child,
          scope.family,
          value.requestId,
          'submit',
        );
      }

      final first = await request();
      var view = await repository.load(scope.child, scope.family);
      expect(view['overview']['coin_balance'], 180);
      expect(view['overview']['frozen_balance'], 120);
      await repository.transition(
        first.toJson()['redemption_id'] as String,
        'reject',
        '本周安排已满',
      );
      view = await repository.load(scope.child, scope.family);
      expect(view['overview']['coin_balance'], 300);
      expect(view['overview']['frozen_balance'], 0);
      expect(view['overview']['reconciled'], true);
      await requests.acknowledge(scope.child, scope.family, first.requestId);
      final second = await request(),
          id = second.toJson()['redemption_id'] as String;
      await repository.transition(id, 'approve', '已安排周末');
      await repository.transition(id, 'fulfill', '已一起观看');
      final before = await ledger(user.client, scope.child);
      await repository.transition(id, 'fulfill', '已一起观看');
      expect(await ledger(user.client, scope.child), before);
      view = await repository.load(scope.child, scope.family);
      expect(view['overview']['coin_balance'], 180);
      expect(view['overview']['frozen_balance'], 0);
      expect(view['overview']['reconciled'], true);
      expect((view['redemptions'] as List).map((r) => r['status']).toSet(), {
        'rejected',
        'fulfilled',
      });
      expect((view['rewards'] as List).single['stock_available'], 1);
    },
  );

  test(
    'each redemption ledger row opens the original request after catalog changes',
    () async {
      final user = await account(), scope = await seed(user.client);
      final store = OfflineStore(NativeDatabase.memory());
      addTearDown(store.close);
      final repository = SupabaseEconomyRepository(
        user.client,
        store: store,
        includeInactive: (_) => true,
      );
      addTearDown(repository.dispose);
      await repository.saveReward(scope.family, {
        'title': '亲子阅读',
        'cost': 120,
        'rules': '选一本书一起读',
      });
      final initial = await repository.load(scope.child, scope.family);
      for (final reward in initial['rewards'] as List) {
        await repository.request(
          scope.child,
          reward['id'] as String,
          uuid.v4(),
          reward['version'] as int,
        );
      }
      final requested = await repository.load(scope.child, scope.family);
      final ids = {
        for (final row in requested['redemptions'] as List)
          row['reward_title'] as String: row['id'] as String,
      };
      expect(ids.keys, unorderedEquals(['家庭电影', '亲子阅读']));
      await repository.saveReward(scope.family, {
        'title': '新电影名',
        'cost': 135,
        'rules': '新规则',
        'expected_version': scope.reward['version'],
      }, rewardId: scope.reward['id'] as String);
      await repository.transition(ids['家庭电影']!, 'reject', '周末改期');
      await repository.transition(ids['亲子阅读']!, 'approve', '已安排');
      await repository.transition(ids['亲子阅读']!, 'fulfill', '已读完');

      final before = await ledger(user.client, scope.child);
      final page = await repository.page(scope.child, scope.family, 'ledger');
      final rows = page.items
          .where((row) => ids.values.contains(row['source_id']))
          .toList();
      expect(rows, hasLength(4));
      for (final row in rows) {
        final source = row['source_id'] as String;
        final title = ids.entries.singleWhere((r) => r.value == source).key;
        expect(row['reward_title'], title);
        final details = await repository.redemptionDetails(
          scope.child,
          scope.family,
          row['id'] as String,
          source,
        );
        expect(details.entry['id'], row['id']);
        expect(details.redemption!['id'], source);
        expect(details.redemption!['reward_title'], title);
        expect(details.redemption!['frozen_amount'], 120);
        expect(
          details.redemption!['reward_rules'],
          title == '家庭电影' ? '周末一起观看' : '选一本书一起读',
        );
        expect(
          details.redemption!['decision_reason'],
          title == '家庭电影' ? '周末改期' : '已读完',
        );
      }
      final after = await repository.load(scope.child, scope.family);
      expect(after['overview']['coin_balance'], 180);
      expect(after['overview']['frozen_balance'], 0);
      final row = rows.firstWhere(
        (e) => e['source_type'] == 'redemption_refund',
      );
      final container = ProviderContainer(
        overrides: [
          activeParentFamilyProvider.overrideWithValue(scope.family),
          economyRepositoryProvider.overrideWithValue(repository),
          economyDataProvider((
            childId: scope.child,
            familyId: scope.family,
          )).overrideWith((ref) async => after),
        ],
      );
      addTearDown(container.dispose);
      final detail = redemptionLedgerProvider((
        child: scope.child,
        family: scope.family,
        entryId: row['id'] as String,
        sourceId: row['source_id'] as String,
      ));
      user.network.offline = true;
      final listener = container.listen(detail, (_, _) {});
      addTearDown(listener.close);
      final cached = await container.read(detail.future);
      expect(cached.cachedAt, after['fetched_at']);
      expect(cached.redemption!['id'], ids['家庭电影']);
      expect(cached.redemption!['status'], 'rejected');
      user.network.offline = false;
      await user.client.rpc<void>(
        'revoke_parent_authorization',
        params: {'target_family_id': scope.family},
      );
      await expectLater(
        container.refresh(detail.future),
        throwsA(isA<PostgrestException>()),
      );
      expect(await ledger(user.client, scope.child), before);
    },
  );

  test(
    'real first pages survive file reopen offline and refresh changed server prices on reconnection',
    () async {
      final user = await account(), scope = await seed(user.client);
      final directory = await Directory.systemTemp.createTemp(
        'economy-http-cache-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/cache.sqlite');
      var store = OfflineStore(NativeDatabase(file));
      addTearDown(() => store.close());
      var repository = SupabaseEconomyRepository(user.client, store: store);
      final online = await repository.load(scope.child, scope.family);
      await store.close();
      repository.dispose();
      await SupabaseEconomyRepository(user.client).saveReward(scope.family, {
        'title': '家庭电影',
        'cost': 140,
        'expected_version': scope.reward['version'],
        'stock_total': 2,
      }, rewardId: scope.reward['id'] as String);
      store = OfflineStore(NativeDatabase(file));
      repository = SupabaseEconomyRepository(user.client, store: store);
      user.network.offline = true;
      final offline = await repository.load(scope.child, scope.family);
      expect(offline['offline'], true);
      expect(offline['fetched_at'], online['fetched_at']);
      expect((offline['rewards'] as List).single['cost'], 120);
      user.network.offline = false;
      final fresh = await repository.load(scope.child, scope.family);
      expect(fresh['offline'], false);
      expect((fresh['rewards'] as List).single['cost'], 140);
    },
  );

  test(
    'real committed redemption with lost response restores original request and never freezes twice',
    () async {
      final user = await account(), scope = await seed(user.client);
      final directory = await Directory.systemTemp.createTemp(
        'economy-http-command-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/cache.sqlite');
      var store = OfflineStore(NativeDatabase(file));
      addTearDown(() => store.close());
      await SupabaseEconomyRepository(
        user.client,
        store: store,
      ).load(scope.child, scope.family);
      var queue = commands(user.client, store);
      final request = await queue.prepare(
        scope.child,
        scope.family,
        {
          'kind': 'redeem',
          'reward_id': scope.reward['id'],
          'version': scope.reward['version'],
        },
        {'title': '家庭电影', 'cost': 120},
      );
      user.network.loseCommandReply = true;
      await expectLater(
        queue.resolve(scope.child, scope.family, request.requestId, 'submit'),
        throwsA(isA<http.ClientException>()),
      );
      expect(user.network.lost, 1);
      await store.close();
      store = OfflineStore(NativeDatabase(file));
      queue = commands(user.client, store);
      user.network.offline = true;
      expect(
        (await queue.pending(scope.child, scope.family))!.requestId,
        request.requestId,
      );
      await expectLater(
        SupabaseEconomyRepository(
          user.client,
          store: store,
        ).load(scope.child, scope.family),
        throwsA(isA<SocketException>()),
      );
      user.network.offline = false;
      final receipt = await queue.resolve(
        scope.child,
        scope.family,
        request.requestId,
        'inspect',
      );
      expect(receipt.status, 'applied');
      final before = await ledger(user.client, scope.child);
      await queue.resolve(
        scope.child,
        scope.family,
        request.requestId,
        'submit',
      );
      expect(await ledger(user.client, scope.child), before);
      final view = await SupabaseEconomyRepository(
        user.client,
        store: store,
      ).load(scope.child, scope.family);
      expect(view['overview']['coin_balance'], 180);
      expect(view['overview']['frozen_balance'], 120);
      expect(view['overview']['reconciled'], true);
      expect(view['redemptions'], hasLength(1));
    },
  );

  test(
    'real foreign account cannot read the family or reuse another accounts cached snapshot',
    () async {
      final user = await account(),
          scope = await seed(user.client),
          outsider = await account();
      final store = OfflineStore(NativeDatabase.memory());
      addTearDown(store.close);
      await SupabaseEconomyRepository(
        user.client,
        store: store,
      ).load(scope.child, scope.family);
      final other = SupabaseEconomyRepository(outsider.client, store: store);
      await expectLater(
        other.load(scope.child, scope.family),
        throwsA(isA<PostgrestException>()),
      );
      outsider.network.offline = true;
      await expectLater(
        other.load(scope.child, scope.family),
        throwsA(isA<SocketException>()),
      );
      user.network.offline = true;
      expect(
        (await SupabaseEconomyRepository(
          user.client,
          store: store,
        ).load(scope.child, scope.family))['offline'],
        true,
      );
    },
  );

  test(
    'real review reward statement follows the original three answers and coin approval',
    () async {
      final user = await account();
      final hour = DateTime.now().toUtc().hour;
      final zone = hour < 12 ? 'Etc/GMT-8' : 'Etc/GMT+5';
      final scope = await seed(user.client, timezone: zone);
      final review = SupabaseReviewRepository(user.client);
      final economy = SupabaseEconomyRepository(
        user.client,
        includeInactive: (_) => true,
      );
      addTearDown(economy.dispose);
      await economy.limit(scope.child, 19);
      for (final prompt in ['2 + 2', '1 + 3', '0 + 4']) {
        await review.save(scope.child, {
          'kind': 'question',
          'subject': 'math',
          'prompt': prompt,
          'answers': ['4'],
          'ocr_confirmed': true,
        });
      }
      final task = await user.client.rpc<String>(
        'generate_daily_wrong_review_task',
        params: {'target_child_id': scope.child},
      );
      await review.transition(task, 'start');
      final items = (await review.task(task))['items'] as List;
      expect(items, hasLength(3));
      for (final item in items) {
        await review.answer(
          task,
          item['wrong_question_id'] as String,
          item['prompt'] == '0 + 4' ? '3' : '4',
          uuid.v4(),
        );
      }
      final page = await economy.page(scope.child, scope.family, 'ledger');
      final entries = page.items
          .where((row) => row['review_task_id'] == task)
          .toList();
      expect(entries, hasLength(2));
      expect(
        page.items
            .where((row) => row['source_type'] == 'parent_adjustment')
            .every((row) => row['review_task_id'] == null),
        true,
      );
      Future<Map<String, int>> totalsFor(Map<String, dynamic> row) async {
        final statement = await economy.reviewRewardStatement(
          scope.child,
          scope.family,
          row['id'] as String,
          task,
        );
        expect(
          statement.items.map((i) => i['prompt']),
          items.map((i) => i['prompt']),
        );
        for (final item in statement.items) {
          expect(item['reward_coins'], item['result'] == true ? 15 : 0);
        }
        return statement.totals;
      }

      final totals = await totalsFor(entries.first);
      expect(totals, {
        'earned_coins': 30,
        'earned_xp': 30,
        'credited_coins': 19,
        'credited_xp': 30,
        'pending_coins': 11,
        'rejected_coins': 0,
      });
      final pending = await economy.page(scope.child, scope.family, 'pending');
      await economy.decide(
        pending.items.single['id'] as String,
        true,
        '确认本次复习',
      );
      final approved = (await economy.page(
        scope.child,
        scope.family,
        'ledger',
      )).items.singleWhere((row) => row['source_type'] == 'coin_approval');
      expect(await totalsFor(approved), {
        ...totals,
        'credited_coins': 30,
        'pending_coins': 0,
      });
      expect(
        (await economy.load(
          scope.child,
          scope.family,
        ))['overview']['coin_balance'],
        330,
      );
      await user.client.rpc<void>(
        'revoke_parent_authorization',
        params: {'target_family_id': scope.family},
      );
      await expectLater(
        totalsFor(approved),
        throwsA(isA<PostgrestException>()),
      );
    },
  );

  test(
    'real adjustment audit reveals original actor and reason only with current server PIN',
    () async {
      final user = await account(), scope = await seed(user.client);
      final repository = SupabaseEconomyRepository(
        user.client,
        includeInactive: (_) => true,
      );
      final view = await repository.load(scope.child, scope.family);
      expect(view['family_timezone'], 'Asia/Shanghai');
      final entry =
          (view['ledger'] as List).firstWhere(
                (row) => row['asset_type'] == 'coin',
              )
              as Map;
      final before = await ledger(user.client, scope.child);
      final details = await repository.adjustmentDetails(
        scope.child,
        scope.family,
        entry['id'] as String,
      );
      expect(details.audit!['reason'], '本机兑换流程验证');
      expect(details.audit!['coins'], 300);
      expect(details.audit!['actor']['is_self'], true);
      expect(
        details.audit!['actor']['email'],
        user.client.auth.currentUser!.email,
      );
      expect(details.entry.containsKey('idempotency_key'), false);
      await user.client.rpc<void>(
        'revoke_parent_authorization',
        params: {'target_family_id': scope.family},
      );
      await expectLater(
        repository.adjustmentDetails(
          scope.child,
          scope.family,
          entry['id'] as String,
        ),
        throwsA(isA<PostgrestException>()),
      );
      expect(await ledger(user.client, scope.child), before);
    },
  );
}
