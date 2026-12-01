import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import pg from 'pg';

export async function reviewSnoozeCases({client,scalar,login,denied,check}) {
  const user=randomUUID(),auth=()=>login(user,'review-snooze');
  await client.query('reset role');
  await client.query('insert into auth.users values($1,$2)',[user,'snooze@example.test']);
  const zone=await scalar("select name from pg_timezone_names where name like 'Etc/GMT%' and extract(hour from now() at time zone name)=12 limit 1");
  assert.ok(zone);
  await auth();await client.query("select public.onboard_family('Snooze',$1,'Review',1::smallint)",[zone]);
  const family=await scalar('select id from public.families where owner_user_id=$1',[user]);
  const child=await scalar('select id from public.children where family_id=$1',[family]);
  await client.query("select public.set_parent_pin($1,'2468')",[family]);
  await client.query("select public.verify_parent_pin($1,'2468')",[family]);
  const question=await scalar('select public.save_review_question($1,$2)',[child,
    {kind:'pinyin',subject:'chinese',prompt:'银行',answers:['yín háng'],context:'去银行存钱',pronunciation_confirmed:true}]);
  const overview=await scalar('select public.review_overview($1)',[child]),task=overview.task_id;
  const set=(delay,revision,key=randomUUID())=>scalar('select public.set_review_reminder($1,$2,$3,$4)',[task,delay,key,revision]);
  const state=()=>scalar('select public.review_reminder_state($1)',[task]);
  const reminders=()=>client.query('select * from public.load_task_reminders($1)',[child]);
  let saved,originalKey=randomUUID();
  await check('review snooze is idempotent without PIN and leaves task, snapshots, mastery and wallet unchanged',async()=>{
    assert.equal(overview.reminder.revision,0);assert.equal(overview.reminder.allowed,true);
    const before=await scalar('select to_jsonb(t) from public.task_instances t where id=$1',[task]);
    const q=await scalar('select to_jsonb(w) from public.wrong_questions w where id=$1',[question]);
    const items=await scalar('select public.load_review_task($1)',[task]);
    await login(user,'without-pin');
    saved=await set(15,0,originalKey);assert.equal(saved.revision,1);assert.ok(saved.remind_local.endsWith(zone));
    assert.deepEqual(await set(15,0,originalKey),saved);
    assert.deepEqual(await scalar('select to_jsonb(t) from public.task_instances t where id=$1',[task]),before);
    assert.deepEqual(await scalar('select to_jsonb(w) from public.wrong_questions w where id=$1',[question]),q);
    assert.deepEqual(await scalar('select public.load_review_task($1)',[task]),items);
    assert.equal(await scalar('select coin_balance+xp from public.wallets where child_id=$1',[child]),0);
    assert.equal(await scalar("select count(*)::int from public.audit_logs where action='review_reminder_changed' and target_id=$1",[task]),0); // PIN-restricted audit reads
    await auth();
    assert.equal(await scalar("select count(*)::int from public.audit_logs where action='review_reminder_changed' and target_id=$1",[task]),1);
  });
  await check('competing review snoozes use revisions and cancellation cannot be undone by a stale retry',async()=>{
    await assert.rejects(set(30,0),{code:'40001'});
    await denied('select public.set_review_reminder($1,30,$2,0)',[task,originalKey]);
    const peers=await Promise.all([1,2].map(async()=>{
      const peer=new pg.Client(client.connectionParameters);
      await peer.connect();await peer.query("select set_config('request.jwt.claims',$1,false)",[JSON.stringify({sub:user,role:'authenticated',session_id:randomUUID()})]);
      await peer.query('set role authenticated');return peer;
    }));
    try {
      const results=await Promise.allSettled(peers.map((peer,index)=>peer.query('select public.set_review_reminder($1,$2,$3,1)',[task,index===0?30:60,randomUUID()])));
      assert.equal(results.filter(r=>r.status==='fulfilled').length,1);
      assert.equal(results.find(r=>r.status==='rejected').reason.code,'40001');
    } finally {await Promise.all(peers.map(peer=>peer.end()));}
    saved=await state();assert.equal(saved.revision,2);
    assert.equal((await reminders()).rows.filter(r=>r.tasks.some(t=>t.task_id===task)).length,1);
    const cancelled=await set(0,2);assert.equal(cancelled.remind_at,null);assert.equal(cancelled.revision,3);
    await assert.rejects(set(15,0,originalKey),{code:'40001'});
    assert.equal((await reminders()).rows.length,0);
  });
  await check('snooze rejects disabled reminders, quiet hours and invalid delays',async()=>{
    for(const delay of [-1,1,120,null]) await assert.rejects(set(delay,3));
    await client.query("insert into public.reminder_settings(child_id,enabled,quiet_start,quiet_end) values($1,false,'00:00','00:00')",[child]);
    await assert.rejects(set(15,3),/家长已关闭/);
    await client.query("update public.reminder_settings set enabled=true,quiet_start='00:00',quiet_end='23:59' where child_id=$1",[child]);
    await assert.rejects(set(15,3),/安静时段/);
    await client.query("update public.reminder_settings set quiet_start='00:00',quiet_end='00:00' where child_id=$1",[child]);
    assert.equal((await state()).revision,3);
  });
  await check('snooze enforces family day and quiet hours at acceptance and preserves the original receipt on replay', async () => {
    await client.query('begin');
    try {
      await client.query('reset role');
      await client.query("update public.families set timezone='Asia/Shanghai' where id=$1", [family]);
      await client.query("update public.task_instances set due_date='2030-01-01' where id=$1", [task]);
      // The rolled-back clocks can coincide, or model a request waiting for a task lock.
      await client.query(`create or replace function pg_catalog.now() returns timestamptz language sql stable
          as $$select current_setting('fixture.snooze_began')::timestamptz$$;
        create or replace function pg_catalog.clock_timestamp() returns timestamptz language sql volatile
          as $$select current_setting('fixture.snooze_at')::timestamptz$$;
        discard plans`);
      const setTimes = (began, accepted = began) => client.query(
        "select set_config('fixture.snooze_began',$1,true), set_config('fixture.snooze_at',$2,true)",
        [began, accepted],
      );
      await setTimes('2030-01-01 12:00:00+08');
      await auth();
      await client.query('savepoint reminder');
      for (const [acceptedAt, error] of [
        ['2030-01-01 22:58:59+08', null],
        ['2030-01-01 22:59:00+08', /跨到次日/],
        ['2030-01-01 23:59:59+08', /跨到次日/],
        ['2030-01-02 00:00:00+08', /已结束/],
      ]) {
        await setTimes(acceptedAt);
        if (error) {
          await assert.rejects(set(60,3), error);
        } else {
          const receipt = await set(60,3);
          assert.equal(Date.parse(receipt.remind_at), Date.parse('2030-01-01T23:59:00+08:00'));
        }
        await client.query('rollback to savepoint reminder');
      }
      await client.query('reset role');
      const settings = await client.query("update public.reminder_settings set quiet_start='21:00',quiet_end='07:00' where child_id=$1", [child]);
      assert.equal(settings.rowCount,1);
      await auth();
      await client.query('savepoint quiet');
      await setTimes('2030-01-01 20:43:29+08', '2030-01-01 20:44:01+08');
      await assert.rejects(set(15,3), /安静时段/);
      await client.query('rollback to savepoint quiet');
      await setTimes('2030-01-01 23:59:59+08', '2030-01-02 00:00:00+08');
      await assert.rejects(set(15,3), /已结束/);
      await client.query('rollback to savepoint quiet');

      const began = '2030-01-01T06:43:29+08:00', accepted = '2030-01-01T06:44:01+08:00';
      await setTimes(began, accepted);
      const key = randomUUID();
      const scheduled = await set(15,3,key);
      assert.equal(scheduled.revision,4);
      assert.equal(Date.parse(scheduled.remind_at), Date.parse('2030-01-01T07:00:00+08:00'));
      await setTimes(began, '2030-01-01T07:00:01+08:00');
      const replay = await set(15,3,key);
      assert.equal(replay.revision,4);
      assert.equal(replay.remind_at,null);
      assert.deepEqual(await state(),replay);
      await client.query('reset role');
      const stored = (await client.query(`select requested_at,remind_at from public.review_reminder_requests
        where task_id=$1 and command_id=$2`, [task,key])).rows;
      assert.equal(stored.length,1);
      assert.equal(stored[0].requested_at.getTime(),Date.parse(accepted));
      assert.equal(stored[0].remind_at.getTime(),Date.parse(scheduled.remind_at));
      const audit = (await client.query(`select created_at from public.audit_logs where target_id=$1
        and action='review_reminder_changed' and details->>'revision'='4'`, [task])).rows;
      assert.equal(audit.length,1);
      assert.equal(audit[0].created_at.getTime(),Date.parse(accepted));
    } finally {
      await client.query('rollback');
      // Invalidate any PL/pgSQL plan that inlined a fixture clock on this connection.
      await client.query('discard plans');
    }
  });
  await check('snooze merges with normal reminders and respects current quiet policy and terminal cancellation',async()=>{
    saved=await set(15,3);
    await client.query('reset role');
    await client.query("insert into public.task_instances(child_id,title,due_date,source_type,idempotency_key,scheduled_at) values($1,'Same slot',(now() at time zone $2)::date,'parent_template',$3,$4)",[child,zone,randomUUID(),saved.remind_at]);
    await auth();
    const merged=(await reminders()).rows.find(r=>new Date(r.remind_at).getTime()===new Date(saved.remind_at).getTime());
    assert.equal(merged.tasks.length,2);assert.equal(merged.delivery_policy.timezone,zone);
    await client.query("update public.reminder_settings set quiet_end='23:59' where child_id=$1",[child]);
    assert.equal((await reminders()).rows.length,0);
    await client.query("update public.reminder_settings set quiet_end='00:00' where child_id=$1",[child]);
    await client.query('select public.abandon_task($1)',[task]);
    assert.equal((await state()).remind_at,null);assert.equal((await state()).allowed,false);
    assert.ok((await reminders()).rows.every(r=>r.tasks.every(t=>t.task_id!==task)));
    await assert.rejects(set(15,5),/已结束/);
  });
  await check('snooze storage is private, included in child export and cascades with deletion',async()=>{
    await denied('select * from public.review_reminder_requests');
    const preview=await scalar('select public.preview_child_export($1)',[child]);
    assert.equal(preview.counts.review_reminders,1);
    await login();await denied('select public.review_reminder_state($1)',[task]);
    await denied('select public.set_review_reminder($1,15,$2,5)',[task,randomUUID()]);
    await client.query('reset role');await client.query('set role anon');await denied('select public.review_reminder_state($1)',[task]);
    await client.query('reset role');await client.query('delete from public.task_instances where id=$1',[task]);
    assert.equal(await scalar('select count(*)::int from public.review_reminder_requests where task_id=$1',[task]),0);
    await login();
  });
}
