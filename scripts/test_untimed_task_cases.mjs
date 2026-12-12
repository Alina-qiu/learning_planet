import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {setTimeout as delay} from 'node:timers/promises';
import pg from 'pg';
import {daytimeReviewZone} from './fixtures/review_generation.mjs';

export async function untimedTaskCases({client, scalar, login, check}) {
  const owner = randomUUID(), outsider = randomUUID();
  await client.query('reset role');
  for (const id of [owner, outsider]) await client.query('insert into auth.users values($1,$2)', [id, id+'@example.test']);
  await login(owner);
  const zone = await daytimeReviewZone(scalar);
  const family = await scalar("select public.onboard_family('Task trial',$1,'Child',1::smallint)", [zone]);
  const child = await scalar('select id from public.children where family_id=$1', [family]);
  const day = await scalar('select public.family_today($1)', [child]);
  await scalar("select public.set_parent_pin($1,'2468')", [family]);
  await scalar("select public.verify_parent_pin($1,'2468')", [family]);
  async function task(title, minimum) {
    const template = await scalar('select public.save_task_schedule($1,$2)', [child, {
      title, recurrence:'once', starts_on:day, ends_on:day, start_time:'00:00', due_time:'23:59',
      coins:8, xp:9, minimum_seconds:minimum,
    }]);
    return scalar('select id from public.task_instances where template_id=$1', [template]);
  }
  const online = await task('Ready to check off', 0), offline = await task('Saved offline', 0);
  const timed = await task('Timed', 60), future = await task('Another family day', 0);
  await scalar("select public.save_review_question($1,$2)", [child, {
    kind:'question', subject:'math', prompt:'1+1', answers:['2'],
  }]);
  const cutoff = await scalar('select ((public.family_today($1)::date)::timestamp at time zone $2)::text', [child, zone]);
  await client.query('reset role');
  await client.query("update public.task_instances set due_date=due_date+1 where id=$1", [future]);
  await client.query("update public.task_instances set status='scheduled',created_at=$2::timestamptz-interval '1 day' where id=$1", [offline,cutoff]);
  await login(owner, 'child-mode');
  const snapshot = await scalar('select public.task_sync_snapshot($1)', [child]);
  assert.equal(await scalar('select public.has_parent_authorization($1)', [family]), false);
  const complete = id => scalar('select to_jsonb(public.complete_task($1,$2))', [id, randomUUID()]);
  const apply = command => scalar('select public.apply_task_command($1)', [command]);
  const command = (id, extra={}) => ({command_id:randomUUID(), kind:'complete', task_id:id,
    lease_id:snapshot.lease_id, expected_version:snapshot.tasks.find(t => t.id===id).sync_version,
    occurred_at:snapshot.server_at, ...extra});
  function checkUntimed(row) {
    assert.equal(row.status, 'completed');
    assert.equal(row.started_at, null);
    assert.equal(row.start_observed_at, null);
    assert.equal(row.start_origin, 'unknown');
    assert.equal(row.active_started_at, null);
    assert.equal(row.accumulated_seconds, 0);
    assert.equal(row.completion_reason, null);
  }
  const wallet = () => scalar('select jsonb_build_array(coin_balance,xp) from public.wallets where child_id=$1', [child]);
  const entries = id => scalar('select count(*)::int from public.ledger_entries where source_id=$1', [id]);
  await check('ordinary untimed check-off needs no start or PIN and does not record a timer or start origin', async () => {
    checkUntimed(await complete(online));
    checkUntimed(await complete(online));
    assert.deepEqual(await wallet(), [8,9]);
    assert.equal(await entries(online), 2);
  });
  await check('untimed check-off retains minimum, family-day, membership, review and lease boundaries', async () => {
    for (const id of [timed, future]) {
      await assert.rejects(complete(id));
      assert.equal((await apply(command(id))).outcome, 'conflict');
      assert.equal(await entries(id), 0);
    }
    // The task and lease are old enough for both timestamps. The same task
    // becomes eligible at family midnight, independently of the time of replay.
    await client.query('reset role');
    await client.query("update public.task_sync_leases set issued_at=$2::timestamptz-interval '1 day' where id=$1", [snapshot.lease_id,cutoff]);
    await login(owner, 'child-mode');
    const earlier = await scalar("select ($1::timestamptz-interval '1 microsecond')::text", [cutoff]);
    assert.equal((await apply(command(offline,{occurred_at:earlier}))).outcome, 'conflict');
    assert.equal((await apply(command(offline,{lease_id:randomUUID()}))).outcome, 'conflict');
    const review = snapshot.tasks.find(t => t.source_type==='automatic_wrong_review');
    assert.ok(review);
    await assert.rejects(complete(review.id));
    assert.equal((await apply(command(review.id))).outcome, 'conflict');
    await login(outsider);
    await assert.rejects(complete(offline));
    await assert.rejects(apply(command(offline)));
    await login(owner, 'child-mode');
    assert.equal(await entries(offline), 0);
  });
  await check('concurrent device check-offs and a lost offline acknowledgement produce one ledger award', async () => {
    const first = command(offline, {occurred_at:cutoff}), second = {...first, command_id:randomUUID()};
    const peer = new pg.Client(client.connectionParameters);
    await peer.connect();
    try {
      await peer.query("select set_config('request.jwt.claims',$1,false)", [await scalar("select current_setting('request.jwt.claims')")]);
      await peer.query('set role authenticated');
      const results = await Promise.all([apply(first), peer.query('select public.apply_task_command($1) result', [second]).then(r=>r.rows[0].result)]);
      assert.deepEqual(results.map(r=>r.outcome).sort(), ['already_completed','applied']);
      for (const r of results) checkUntimed(r.task);
      checkUntimed((await apply(first)).task);
      checkUntimed(await complete(offline));
      assert.deepEqual(await wallet(), [16,18]);
      assert.equal(await entries(offline), 2);
    } finally { await peer.end(); }
  });
  await check('a pending untimed plan check-off observes a simultaneous final settlement before posting rewards', async () => {
    await login(owner);
    const template = await scalar('select public.save_task_schedule($1,$2)', [child, {
      title: 'Ending plan', recurrence: 'daily', starts_on: day, ends_on: day, start_time: '00:00', due_time: '23:59',
      coins: 8, xp: 9, minimum_seconds: 0, long_plan: true, minimum_rate: 1, bonus_coins: 10, bonus_xp: 10,
    }]);
    const plan = await scalar('select id from public.long_plans where template_id=$1', [template]);
    const id = await scalar('select id from public.task_instances where template_id=$1', [template]);
    await client.query('reset role');
    await client.query('update public.task_templates set starts_on=starts_on-1, ends_on=ends_on-1 where id=$1', [template]);
    await client.query('update public.task_instances set due_date=due_date-1 where id=$1', [id]);
    await login(owner);
    const fresh = await scalar('select public.task_sync_snapshot($1)', [child]);
    const finish = {kind: 'complete', task_id: id, command_id: randomUUID(), lease_id: fresh.lease_id,
      occurred_at: fresh.server_at, expected_version: fresh.tasks.find(t => t.id === id).sync_version};
    const peer = new pg.Client(client.connectionParameters);
    await peer.connect();
    let open = false, pending;
    try {
      await peer.query("select set_config('request.jwt.claims',$1,false)", [JSON.stringify({sub: owner, role: 'authenticated', session_id: 'child-mode'})]);
      await peer.query('set role authenticated');
      await peer.query("set statement_timeout='15s'");
      await client.query('begin');
      open = true;
      assert.equal(Number(await scalar('select public.settle_long_plan($1)', [plan])), 0);
      pending = peer.query('select public.apply_task_command($1) result', [finish])
        .then(r => r.rows[0].result, error => ({error}));
      const deadline = Date.now()+8000;
      while (!await scalar('select pg_backend_pid()=any(pg_blocking_pids($1))', [peer.processID])) {
        assert.ok(Date.now() < deadline, 'Expected the check-off to wait for plan settlement');
        await delay(10);
      }
      await client.query('commit');
      open = false;
      assert.equal((await pending).outcome, 'conflict');
      await assert.rejects(complete(id));
      assert.equal(await entries(id), 0);
    } finally {
      if (open) await client.query('rollback');
      if (pending) await pending;
      await peer.end();
    }
  });
}
