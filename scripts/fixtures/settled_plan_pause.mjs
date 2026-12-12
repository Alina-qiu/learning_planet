import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';

export async function seedSettledPlanTimer({client,scalar,login}) {
  const owner=randomUUID();
  await client.query('reset role');
  await client.query('insert into auth.users values($1,$2)',[owner,owner+'@example.test']);
  await login(owner);
  const family=await scalar("select public.onboard_family('Evening tasks','Asia/Shanghai','Reader',2::smallint)");
  await scalar("select public.set_parent_pin($1,'2468')",[family]);
  await scalar("select public.verify_parent_pin($1,'2468')",[family]);
  const child=await scalar('select id from public.children where family_id=$1',[family]);
  const day=await scalar('select public.family_today($1)',[child]);
  const template=await scalar('select public.save_task_schedule($1,$2)',[child,{
    title:'Evening reading',recurrence:'daily',starts_on:day,ends_on:day,start_time:'21:00',due_time:'23:59',
    coins:8,xp:9,minimum_seconds:60,long_plan:true,minimum_rate:1,bonus_coins:10,bonus_xp:10,
  }]);
  const plan=await scalar('select id from public.long_plans where template_id=$1',[template]);
  const task=await scalar('select id from public.task_instances where template_id=$1',[template]);
  const snapshot=()=>scalar('select public.task_sync_snapshot($1)',[child]);
  const first=await snapshot();
  const command={kind:'start',task_id:task,command_id:randomUUID(),lease_id:first.lease_id,
    expected_version:first.tasks.find(t=>t.id===task).sync_version,occurred_at:first.server_at};
  assert.equal((await scalar('select public.apply_task_command($1)',[command])).outcome,'applied');
  // Elapse the final family date and ten active minutes only in this fixture.
  // Freeze the child's pause at minute five to verify no later upload time counts.
  await client.query('reset role');
  await client.query('update public.task_templates set starts_on=starts_on-1,ends_on=ends_on-1 where id=$1',[template]);
  await client.query(`update public.task_instances set due_date=due_date-1,
    created_at=created_at-interval '10 minutes',started_at=started_at-interval '10 minutes',
    active_started_at=active_started_at-interval '10 minutes' where id=$1`,[task]);
  await client.query("update public.task_sync_leases set issued_at=issued_at-interval '12 minutes' where id=$1",[first.lease_id]);
  await login(owner);
  const ended=await scalar('select public.settle_long_plan($1)',[plan]);
  assert.equal(Number(ended),0);
  const current=await scalar('select to_jsonb(t) from public.task_instances t where id=$1',[task]);
  const pausedAt=await scalar("select (active_started_at+interval '5 minutes')::text from public.task_instances where id=$1",[task]);
  const pause={...command,kind:'pause',command_id:randomUUID(),expected_version:current.sync_version,occurred_at:pausedAt};
  return {owner,family,child,task,plan,pause,version:current.sync_version};
}

export async function verifySettledPlanPause({client,scalar,login},fixture) {
  const {owner,family,child,task,plan,pause,version}=fixture;
  await login(owner);
  await scalar("select public.verify_parent_pin($1,'2468')",[family]);
  const send=payload=>scalar('select public.apply_task_command($1)',[payload]);
  const wallet=()=>scalar("select jsonb_build_array(coin_balance,frozen_balance,xp) from public.wallets where child_id=$1",[child]);
  const settlement=()=>scalar('select to_jsonb(p) from public.long_plans p where id=$1',[plan]);
  const original=await settlement();
  assert.ok(original.settled_at);
  assert.equal(Number(original.achieved_rate),0);
  assert.equal((await send({...pause,command_id:randomUUID(),expected_version:version-1})).outcome,'conflict');
  const saved=await send(pause);
  assert.equal(saved.outcome,'applied');
  assert.deepEqual([saved.task.status,saved.task.active_started_at,saved.task.accumulated_seconds,saved.task.sync_version],
    ['paused',null,300,version+1]);
  assert.deepEqual((await send(pause)).task,saved.task);
  for (const kind of ['start','resume','complete']) {
    const next=await send({...pause,kind,command_id:randomUUID(),expected_version:version+1});
    assert.equal(next.outcome,'conflict');
    assert.equal(next.reason,'长期计划已经结算，请联系家长处理');
  }
  const reason='Include the additional minute of reading observed by the parent';
  const record=await scalar('select public.correct_task_time($1,$2,$3,360,$4)',[task,randomUUID(),version+1,reason]);
  assert.equal(record.current.running,false);
  assert.equal(record.current.seconds,360);
  assert.equal((await send(pause)).task.accumulated_seconds,360);
  await client.query('reset role');
  const audit=await scalar("select details from public.audit_logs where action='task.time_corrected' and target_id=$1",[task]);
  assert.equal(audit.reason,reason);
  assert.equal(await scalar('select count(*)::int from public.task_command_receipts where command_id=$1',[pause.command_id]),1);
  assert.deepEqual(await settlement(),original);
  assert.deepEqual(await wallet(),[0,0,0]);
  assert.equal(await scalar('select count(*)::int from public.ledger_entries where child_id=$1',[child]),0);
  await login(owner);
}
