import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {createServer} from 'node:http';
import {withAuthBackend} from './fixtures/auth_backend.mjs';
import {listen, closeServer} from './fixtures/http_test_tools.mjs';
import {realApiClient} from './fixtures/real_api_client.mjs';

const path = '/rest/v1/rpc/create_task_schedule';

// Forward a normal authenticated request and discard the successful response
// after PostgREST commits, before writing any status or bytes to the client.
async function loseFirstResponse(config, token, command) {
  let upstreamStatus;
  let upstreamError;
  let requests = 0;
  const gate = createServer(async (incoming, outgoing) => {
    try {
      assert.equal(incoming.method, 'POST');
      assert.equal(incoming.url, path);
      requests++;
      const body = [];
      for await (const chunk of incoming) body.push(chunk);
      const response = await fetch(config.url + path, {
        method: 'POST',
        headers: {authorization: incoming.headers.authorization,
          apikey: incoming.headers.apikey, 'content-type': 'application/json'},
        body: Buffer.concat(body), signal: AbortSignal.timeout(15000),
      });
      await response.arrayBuffer();
      upstreamStatus = response.status;
    } catch (error) {
      upstreamError = error;
    } finally {
      outgoing.destroy();
    }
  });
  await listen(gate);
  try {
    const client = realApiClient({...config, url: 'http://127.0.0.1:' + gate.address().port});
    await assert.rejects(client.api(path, token, {method: 'POST', body: command}),
      error => error?.cause?.code === 'UND_ERR_SOCKET' || error?.cause?.code === 'ECONNRESET');
    if (upstreamError) throw upstreamError;
    assert.equal(requests, 1);
    assert.equal(upstreamStatus, 200);
  } finally {
    await closeServer(gate);
  }
}

await withAuthBackend(async (config, {database}) => {
  const {api, rpc, account, family} = realApiClient(config);
  const owner = await account();
  const home = await family(owner);
  const sibling = await rpc('create_child', owner.token, {
    target_family_id: home.id, child_nickname: '测试同胞', child_grade: 2,
  });
  const other = await account();
  const otherHome = await family(other);
  const page = token => rpc('task_schedule_page', token, {target_child_id: home.child});
  const today = (await page(owner.token)).family_today;
  const base = {title: '测试任务', recurrence: 'once', starts_on: today, ends_on: today,
    start_time: '08:00', due_time: '20:00', coins: 2, xp: 3, minimum_seconds: 0};
  const ordinary = {target_child_id: home.child, config: base, request_id: randomUUID()};
  const lastDay = new Date(today + 'T12:00:00Z');
  lastDay.setUTCDate(lastDay.getUTCDate() + 7);
  const plan = {target_child_id: home.child, request_id: randomUUID(), config: {
    ...base, title: '测试长期计划', recurrence: 'daily', ends_on: lastDay.toISOString().slice(0,10),
    long_plan: true, minimum_rate: 0.5, bonus_coins: 10, bonus_xp: 11,
    stages: [{completed_count: 2, coins: 4, xp: 5}],
    tiers: [{minimum_rate: 0.9, coins: 15, xp: 16}],
  }};
  const create = (token, command) => rpc('create_task_schedule', token, command);
  async function reject(token, command, status, code) {
    const result = await api(path, token, {method:'POST', body:command});
    assert.equal(result.status, status);
    assert.equal(result.data.code, code);
  }
  const report = token => rpc('learning_report', token, {
    target_child_id: home.child, report_period: 'day', anchor_date: today,
  });
  const before = await report(owner.token);

  await loseFirstResponse(config, owner.token, ordinary);
  await loseFirstResponse(config, owner.token, plan);

  // Obtain a separate GoTrue session for the same synthetic identity. A
  // temporary password avoids weakening or bypassing the email OTP cooldown.
  const password = 'Local-' + randomUUID();
  assert.equal((await api('/auth/v1/user', owner.token, {method: 'PUT', body: {password}})).status, 200);
  const login = await api('/auth/v1/token?grant_type=password', config.anon,
    {method:'POST',body:{email:owner.email, password}});
  assert.equal(login.status, 200);
  assert.equal(login.data.user.id, owner.id);
  const second = login.data.access_token;
  const sessionId = token => JSON.parse(Buffer.from(token.split('.')[1], 'base64url')).session_id;
  assert.notEqual(sessionId(owner.token), sessionId(second));
  await reject(second, plan, 403, '42501');
  await reject(second, {...plan, request_id: randomUUID()}, 403, '42501');
  const verify = async (token, familyId) => assert.equal((await rpc('verify_parent_pin', token,
    {target_family_id: familyId, candidate_pin: '2468'}))[0].verified, true);
  await verify(second, home.id);
  const recover = async command => {
    const [first, replay] = await Promise.all([create(owner.token, command), create(second, command)]);
    assert.equal(first, replay);
    return first;
  };
  const ordinaryId = await recover(ordinary);
  const planId = await recover(plan);
  assert.notEqual(ordinaryId, planId);
  await reject(second, {...plan, config: {...plan.config, title: '不同配置'}}, 400, '22023');
  await reject(second, {...plan, target_child_id: sibling}, 403, '42501');
  await reject(other.token, plan, 403, '42501');
  await reject(other.token, {...plan, target_child_id: otherHome.child}, 403, '42501');
  await rpc('invite_family_parent', owner.token, {target_family_id: home.id, parent_email: other.email});
  assert.equal(await rpc('accept_family_invitations', other.token), 1);
  await verify(other.token, home.id);
  await reject(other.token, plan, 403, '42501');
  await rpc('invite_family_parent', other.token, {target_family_id: otherHome.id, parent_email: owner.email});
  assert.equal(await rpc('accept_family_invitations', owner.token), 1);
  await verify(owner.token, otherHome.id);
  await reject(owner.token, {...plan, target_child_id: otherHome.child}, 403, '42501');

  const freshSibling = {...ordinary, target_child_id: sibling, request_id: randomUUID()};
  const siblingId = await recover(freshSibling);
  const siblingSchedules = await rpc('task_schedule_page', second, {target_child_id: sibling});
  assert.deepEqual(siblingSchedules.items.map(item => item.id), [siblingId]);

  async function assertSchedules(ids) {
    const schedules = await page(second);
    assert.deepEqual(schedules.items.map(item => item.id).sort(), [...ids].sort());
    const long = schedules.items.filter(item => item.long_plans !== null);
    assert.equal(long.length, 1);
    assert.equal(long[0].id, planId);
    assert.equal(long[0].long_plans.plan_stage_rewards.length, 1);
    assert.equal(long[0].long_plans.plan_bonus_tiers.length, 1);
    // Today's single generated instance contributes to an eight-day plan.
    assert.deepEqual(long[0].long_plans.progress, {expected: 8, completed: 0, rate: 0});
    const instances = await api('/rest/v1/task_instances?select=template_id,due_date,source_type' +
      '&child_id=eq.' + home.child + '&due_date=eq.' + today + '&template_id=not.is.null', second);
    assert.equal(instances.status, 200);
    assert.deepEqual(instances.data.map(item => item.template_id).sort(), [...ids].sort());
    assert.equal(instances.data.filter(item => item.source_type === 'long_plan').length, 1);
    const daily = await report(second);
    assert.equal(daily.tasks.expected - before.tasks.expected, ids.length);
    assert.equal(daily.tasks.completed, before.tasks.completed);
  }
  await assertSchedules([ordinaryId, planId]);
  const distinct = await create(second, {...ordinary, request_id: randomUUID()});
  assert.notEqual(distinct, ordinaryId);
  await assertSchedules([ordinaryId, planId, distinct]);

  // The application keeps historical instances when a template is retired.
  // Arrange a physically deleted template to exercise the retained tombstone.
  assert.equal((await database.client.query('delete from public.task_templates where id=$1', [ordinaryId])).rowCount, 1);
  await reject(second, ordinary, 410, 'PT410');
  assert.equal((await page(second)).items.length, 2);
  const counts = (await database.client.query(
    'select count(*)::int as total, count(*) filter (where template_id is null)::int as retired ' +
    'from public.schedule_creation_receipts where child_id=$1', [home.child])).rows[0];
  assert.deepEqual(counts, {total: 3, retired: 1});
  console.log('PASS schedule creation HTTP: two committed responses lost, two sessions, independent PINs, ' +
    'membership and child isolation, distinct requests, one plan and daily instance, report totals and tombstone');
});
