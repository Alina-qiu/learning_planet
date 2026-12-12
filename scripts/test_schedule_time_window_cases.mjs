import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';

// Use the app's template creation RPC and the scheduled generation RPC. Move
// only the templates' recurrence dates to the fixture day so tests can exercise
// specific IANA transitions independently of the date on the database host.
async function scheduleWindowFamily({client, scalar, login}, timezone, day, periods, planTitle) {
  const owner = randomUUID(), session = randomUUID();
  await client.query('reset role');
  await client.query('insert into auth.users values ($1,$2)', [owner, owner+'@schedule.test']);
  const parent = () => login(owner, session);
  await parent();
  const family = await scalar("select public.onboard_family('Schedule clock',$1,'Child',2::smallint)", [timezone]);
  const child = await scalar('select id from public.children where family_id=$1', [family]);
  await scalar("select public.set_parent_pin($1,'2468')", [family]);
  await scalar("select public.verify_parent_pin($1,'2468')", [family]);
  const future = await scalar('select (public.family_today($1)::date+2)::text', [child]);
  const templates = [];
  for (const [title, start, due] of periods) {
    const config = {title, recurrence:'daily', starts_on:future, ends_on:future,
      start_time:start, due_time:due, coins:2, xp:3, minimum_seconds:0};
    if (title === planTitle) Object.assign(config, {long_plan:true, minimum_rate:0.8, bonus_coins:5, bonus_xp:5});
    templates.push(await scalar('select public.create_task_schedule($1,$2,$3)', [child,config,randomUUID()]));
  }
  await client.query('reset role');
  await client.query('update public.task_templates set starts_on=$2, ends_on=$2 where id=any($1::uuid[])', [templates,day]);
  async function generate() {
    await client.query('reset role');
    await scalar("select set_config('request.jwt.claims','{\"role\":\"service_role\"}',false)");
    await client.query('set role service_role');
    return scalar('select public.generate_scheduled_tasks($1,$2::date)', [child,day]);
  }
  async function instances() {
    await client.query('reset role');
    return (await client.query('select * from public.task_instances where template_id=any($1::uuid[]) ' +
      'and due_date=$2 order by array_position($1::uuid[],template_id)', [templates,day])).rows;
  }
  async function report() {
    await parent();
    return (await scalar("select public.learning_report($1,'day',$2::date)", [child,day])).start_metrics;
  }
  return {owner, family, child, templates, parent, generate, instances, report};
}

async function snapshots(client, ids) {
  await client.query('reset role');
  return (await client.query('select to_jsonb(i) as row from public.task_instances i ' +
    'where id=any($1::uuid[]) order by id', [ids])).rows.map(item=>item.row);
}

// Seed at migration 110. The next March transition is in the future regardless
// of when the upgrade runs, while the 2024 transition is a closed historical day.
export async function seedLegacyScheduleWindows(context) {
  const {client,scalar} = context, zone = 'America/New_York';
  const march = new Date(Date.UTC(new Date().getUTCFullYear()+1, 2, 1));
  march.setUTCDate(8+(7-march.getUTCDay())%7);
  const day = march.toISOString().slice(0,10);
  const periods = titles => titles.map(title=>[title,'02:50','03:10']);
  const ordinary = 'Untouched daily', plan = 'Untouched long plan', priorAudit = 'Known prior timezone';
  const main = await scheduleWindowFamily(context,zone,day,periods([ordinary,plan,'Already started','Completed',
    'Updated template','Different stored clock','Command receipt','Posted reward']),plan);
  assert.equal(await main.generate(), 8);
  const tasks = Object.fromEntries((await main.instances()).map(task=>[task.title,task]));
  assert.equal(tasks[plan].source_type,'long_plan');
  assert.equal(tasks[ordinary].source_type,'parent_template');
  for (const task of Object.values(tasks)) {
    assert.equal(task.scheduled_at.toISOString(),day+'T07:50:00.000Z');
    assert.equal(task.due_at.toISOString(),day+'T07:10:00.000Z');
  }
  await client.query("update public.task_instances set status='in_progress',start_origin='child_mode',started_at=now() where id=$1", [tasks['Already started'].id]);
  await client.query("update public.task_instances set status='completed',started_at=now()-interval '2 minutes',completed_at=now() where id=$1", [tasks.Completed.id]);
  await client.query("update public.task_templates set title='Updated after generation',updated_at=clock_timestamp() where id=$1", [tasks['Updated template'].template_id]);
  await client.query("update public.task_instances set due_at=due_at+interval '1 minute' where id=$1", [tasks['Different stored clock'].id]);
  await client.query("insert into public.task_command_receipts(user_id,command_id,task_id,request,outcome,result_version) values($1,$2,$3,'{}','applied',0)",
    [main.owner,randomUUID(),tasks['Command receipt'].id]);
  await client.query("insert into public.ledger_entries(child_id,asset_type,amount,source_type,source_id,idempotency_key) values($1,'coin',2,'task_completion',$2,$3)",
    [main.child,tasks['Posted reward'].id,randomUUID()]);
  async function changeZone(scope, to, version) {
    await scope.parent();
    const result = await scalar('select public.set_family_timezone($1,$2,$3)', [scope.family,to,version]);
    assert.equal(result.outcome,'applied');
  }
  const beforeZone = await scheduleWindowFamily(context,'UTC',day,periods([priorAudit]));
  await changeZone(beforeZone, zone, 0);
  assert.equal(await beforeZone.generate(), 1);
  const afterZone = await scheduleWindowFamily(context,zone,day,periods(['Timezone changed after generation']));
  assert.equal(await afterZone.generate(), 1);
  await changeZone(afterZone, 'UTC', 0);
  await changeZone(afterZone, zone, 1);
  const past = await scheduleWindowFamily(context,zone,'2024-03-10',periods(['Historical unstarted']));
  assert.equal(await past.generate(), 1);
  const scopes = [main,beforeZone,afterZone,past], ids = [];
  for (const scope of scopes) {
    for (const task of await scope.instances()) ids.push(task.id);
  }
  const pastReport = await past.report();
  assert.equal(pastReport.invalid_windows, 1);
  assert.equal(pastReport.eligible, 0);
  const before = await snapshots(client,ids);
  assert.equal(before.length, 11);
  const children = scopes.map(s=>s.child);
  const accounting = () => scalar(`select jsonb_build_object(
    'receipts',(select jsonb_agg(to_jsonb(r) order by request_id) from public.schedule_creation_receipts r where child_id=any($1::uuid[])),
    'commands',(select jsonb_agg(to_jsonb(c) order by command_id) from public.task_command_receipts c where task_id=any($2::uuid[])),
    'ledger',(select jsonb_agg(to_jsonb(l) order by id) from public.ledger_entries l where child_id=any($1::uuid[])),
    'wallets',(select jsonb_agg(to_jsonb(w) order by child_id) from public.wallets w where child_id=any($1::uuid[])))`,[children,ids]);
  const oldAccounts = await accounting();
  assert.deepEqual([oldAccounts.receipts.length,oldAccounts.commands.length,oldAccounts.ledger.length,oldAccounts.wallets.length],[11,1,1,4]);
  return {before,ids,scopes,day,repair:[ordinary,plan,priorAudit],accounting,oldAccounts,past,pastReport};
}

export async function verifyLegacyScheduleWindows(client, legacy) {
  const after = await snapshots(client,legacy.ids);
  assert.equal(after.length,legacy.before.length);
  for (const [index, row] of after.entries()) {
    const old = legacy.before[index];
    if (legacy.repair.includes(old.title)) {
      assert.equal(Date.parse(old.due_at), Date.parse(legacy.day+'T07:10Z'), old.title);
      assert.equal(Date.parse(row.due_at), Date.parse(legacy.day+'T08:10Z'), old.title);
      assert.equal(row.sync_version, old.sync_version+1, old.title);
      assert.deepEqual({...row,due_at:old.due_at,sync_version:old.sync_version},old);
    } else {
      assert.deepEqual(row, old, old.title);
    }
  }
  for (const scope of legacy.scopes) assert.equal(await scope.generate(),0);
  assert.deepEqual(await snapshots(client,legacy.ids),after);
  assert.deepEqual(await legacy.accounting(),legacy.oldAccounts);
  assert.deepEqual(await legacy.past.report(),legacy.pastReport);
}

export async function scheduleTimeWindowCases({client, scalar, login, check}) {
  const west = 'America/New_York', halfHour = 'Australia/Lord_Howe';
  const cases = [
    ['Shanghai remains on its fixed offset', 'Asia/Shanghai', '2024-03-10', [
      ['Ordinary morning','02:30','03:15','2024-03-09T18:30Z','2024-03-09T19:15Z'],
    ]],
    ['New York fall-back keeps the later standard-time occurrence', west, '2024-11-03', [
      ['Both clocks repeat','01:20','01:50','2024-11-03T06:20Z','2024-11-03T06:50Z'],
      ['Crosses the fold','00:45','02:15','2024-11-03T04:45Z','2024-11-03T07:15Z'],
    ]],
    ['Lord Howe fall-back keeps the later half-hour occurrence', halfHour, '2024-04-07', [
      ['Repeated half hour','01:40','02:10','2024-04-06T15:10Z','2024-04-06T15:40Z'],
    ]],
    ['New York spring-forward resolves missing starts while retaining valid endpoints', west, '2024-03-10', [
      ['Previously inverted','02:50','03:10','2024-03-10T07:50Z','2024-03-10T08:10Z'],
      ['Previously empty','02:30','03:30','2024-03-10T07:30Z','2024-03-10T08:30Z'],
      ['Previously shortened','02:30','04:00','2024-03-10T07:30Z','2024-03-10T09:00Z'],
      ['Both in the gap','02:10','02:40','2024-03-10T07:10Z','2024-03-10T07:40Z'],
      ['Only due clock is missing','01:50','02:10','2024-03-10T06:50Z','2024-03-10T07:10Z'],
      ['Valid clocks span the gap','01:30','03:15','2024-03-10T06:30Z','2024-03-10T07:15Z'],
    ]],
    ['Lord Howe spring-forward shifts by 30 minutes', halfHour, '2024-10-06', [
      ['Half-hour transition','02:20','02:35','2024-10-05T15:50Z','2024-10-05T16:05Z'],
    ]],
  ];
  for (const [description, timezone, day, periods] of cases) {
    await check('generated task windows and autonomous-start reports: '+description, async () => {
      const scope = await scheduleWindowFamily({client,scalar,login}, timezone, day, periods);
      assert.equal(await scope.generate(), periods.length);
      const initial = await scope.instances();
      assert.equal(initial.length, periods.length);
      for (const [index, task] of initial.entries()) {
        const [title,,,start,end] = periods[index];
        assert.equal(task.title, title);
        assert.equal(task.scheduled_at.toISOString(), new Date(start).toISOString(), title+' start');
        assert.equal(task.due_at.toISOString(), new Date(end).toISOString(), title+' end');
        assert.ok(task.due_at > task.scheduled_at, title);
        // The production trigger attributes this first transition; the fixture
        // supplies the historical clock that a live start RPC cannot backdate.
        await client.query("update public.task_instances set status='in_progress', start_origin='child_mode', started_at=$2 where id=$1",
          [task.id, task.scheduled_at]);
      }
      const saved = await scope.instances();
      assert.equal(await scope.generate(), 0);
      assert.deepEqual(await scope.instances(), saved);
      const metrics = await scope.report();
      assert.equal(metrics.invalid_windows, 0);
      assert.equal(metrics.eligible, periods.length);
      assert.equal(metrics.autonomous, periods.length);
      assert.equal(metrics.rate, 1);
      // The end is exclusive even when it was advanced across a DST gap.
      await client.query('reset role');
      await client.query('update public.task_instances set started_at=due_at where id=$1', [initial[0].id]);
      const onEnd = await scope.report();
      assert.equal(onEnd.outside_window, 1);
      assert.equal(onEnd.autonomous, periods.length-1);
    });
  }
}
