import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import pg from 'pg';

export async function scheduleCreationCases({client, scalar, login, check}) {
  const owner = randomUUID(), member = randomUUID(), neighbor = randomUUID();
  await client.query('reset role');
  for (const user of [owner, member, neighbor]) {
    await client.query('insert into auth.users values($1,$2)', [user, user+'@schedule.example.test']);
  }
  const auth = (user=owner, session='schedule-creation') => login(user, session);
  async function household(user) {
    await auth(user);
    const family = await scalar("select public.onboard_family('Schedule','Asia/Shanghai','Learner',2::smallint)");
    await scalar("select public.set_parent_pin($1,'2468')", [family]);
    await scalar("select public.verify_parent_pin($1,'2468')", [family]);
    return {family, child:await scalar('select id from public.children where family_id=$1', [family])};
  }
  const other = await household(neighbor);
  const {family, child} = await household(owner);
  const sibling = await scalar("select public.create_child($1,'Sibling',2::smallint)", [family]);
  await client.query('reset role');
  await client.query("insert into public.family_members values($1,$2,'parent')", [family,member]);
  await auth();
  const today = await scalar('select public.family_today($1)', [child]);
  const end = await scalar('select ($1::date+2)::text', [today]);
  const config = {title:'Reading', recurrence:'daily', starts_on:today, ends_on:end, start_time:'00:00', due_time:'23:59',
    coins:1, xp:2, minimum_seconds:0};
  const plan = {...config, long_plan:true, minimum_rate:0.5, bonus_coins:4, bonus_xp:4,
    stages:[{completed_count:1,coins:2,xp:2}], tiers:[{minimum_rate:1,coins:5,xp:5}]};
  const sql = 'select public.create_task_schedule($1,$2,$3) as template';
  const create = (key, input=config, target=child) => scalar(sql,[target,input,key]);
  const originalKey = randomUUID(), ordinaryKey = randomUUID();
  let original, ordinary, siblingTemplate;

  await check('two PIN sessions issuing the same creation simultaneously and a lost response create one plan, task and reward path', async () => {
    const peer = new pg.Client(client.connectionParameters);
    await peer.connect();
    try {
      await peer.query("select set_config('request.jwt.claims',$1,false)", [JSON.stringify({sub:owner,role:'authenticated',session_id:'schedule-peer'})]);
      await peer.query('set role authenticated');
      await peer.query("select public.verify_parent_pin($1,'2468')", [family]);
      const [local, remote] = await Promise.all([create(originalKey,plan), peer.query(sql,[child,plan,originalKey])]);
      original = local;
      assert.equal(remote.rows[0].template, original);
    } finally { await peer.end(); }
    const reordered = Object.fromEntries(Object.entries(plan).reverse());
    assert.equal(await create(originalKey,reordered), original);
    await scalar('select public.generate_scheduled_tasks($1)', [child]);
    assert.equal(await scalar('select count(*)::int from public.task_templates where child_id=$1',[child]),1);
    const planId=await scalar('select id from public.long_plans where template_id=$1',[original]);
    const tasks=(await client.query('select id from public.task_instances where template_id=$1',[original])).rows;
    assert.equal(tasks.length,1);
    assert.equal((await scalar("select public.learning_report($1,'day')",[child])).tasks.expected,1);
    await scalar('select public.complete_task($1,$2)',[tasks[0].id,randomUUID()]);
    assert.equal(await create(originalKey,plan),original);
    assert.equal(await scalar("select count(*)::int from public.ledger_entries where source_id=$1 and source_type='plan_stage'",[planId]),2);
    assert.equal(await scalar('select count(*)::int from public.plan_stage_rewards where plan_id=$1 and awarded_at is not null',[planId]),1);
    assert.notEqual(await create(randomUUID(),plan),original);
    assert.equal((await scalar("select public.learning_report($1,'day')",[child])).tasks.expected,2);
  });
  await check('invalid schedules roll back their receipts; confirmed ordinary templates replay after later edits or disable and never recreate after deletion', async () => {
    await assert.rejects(create(ordinaryKey,{...config,title:''}),{code:'22023'});
    await assert.rejects(create(null),{code:'22023'});
    await assert.rejects(create(ordinaryKey,'[]'),{code:'22023'});
    ordinary = await create(ordinaryKey);
    await scalar('select public.save_task_schedule($1,$2,$3)',[child,{...config,title:'Changed by parent'},ordinary]);
    await scalar('select public.set_schedule_active($1,false)',[ordinary]);
    assert.equal(await create(ordinaryKey),ordinary);
    assert.deepEqual((await client.query('select title,active from public.task_templates where id=$1',[ordinary])).rows,
      [{title:'Changed by parent',active:false}]);
    await assert.rejects(create(ordinaryKey,{...config,coins:99}),{code:'22023'});
    await client.query('reset role');
    await client.query('delete from public.task_templates where id=$1',[ordinary]);
    await auth();
    await assert.rejects(create(ordinaryKey),{code:'PT410'});
    assert.equal(await scalar('select count(*)::int from public.task_templates where child_id=$1',[child]),2);
  });
  await check('schedule replay requires current family membership, creator, child and a live PIN on every call', async () => {
    await assert.rejects(create(originalKey,plan,sibling),{code:'42501'});
    await auth(neighbor);
    await assert.rejects(create(originalKey,plan,child),{code:'42501'});
    await assert.rejects(create(originalKey,plan,other.child),{code:'42501'});
    await auth(owner,'schedule-without-pin');
    await assert.rejects(create(originalKey,plan),{code:'42501'});
    await auth(member);
    await scalar("select public.verify_parent_pin($1,'2468')",[family]);
    await assert.rejects(create(originalKey,plan),{code:'42501'});
    const memberKey = randomUUID();
    siblingTemplate = await create(memberKey,config,sibling);
    await assert.rejects(client.query('select * from public.schedule_creation_receipts'),{code:'42501'});
    await auth();
    await scalar("select public.resolve_family_member_removal($1,$2,$3,'submit')",[family,randomUUID(),{kind:'remove',user_id:member,version:1}]);
    await auth(member);
    await assert.rejects(create(memberKey,config,sibling),{code:'42501'});
    await assert.rejects(create(randomUUID(),config,sibling),{code:'42501'});
    await auth();
    assert.equal(await scalar('select title from public.task_templates where id=$1',[siblingTemplate]),config.title);
  });
  await check('child data export includes the resulting plan once and excludes internal creation receipts; child deletion erases only its own receipts', async () => {
    const counts = (await scalar('select public.preview_child_export($1)',[child])).counts;
    const job = randomUUID();
    await scalar("select public.prepare_child_export($1,$2,$3,'导出孩子数据')",[child,job,counts]);
    const templates = await scalar("select public.read_child_export_page($1,'task_templates',0)",[job]);
    assert.equal(templates.rows.filter(row=>row.id===original).length,1);
    assert.ok(templates.rows.every(row=>row.child_id===child && !Object.hasOwn(row,'config_hash')));
    assert.ok(!JSON.stringify(templates).includes(originalKey));
    await assert.rejects(client.query("select public.read_child_export_page($1,'schedule_creation_receipts',0)",[job]));
    const deleting=(await scalar('select public.preview_child_deletion($1)',[child])).counts;
    await scalar("select public.request_child_deletion($1,$2,$3,'永久删除孩子')",[child,randomUUID(),deleting]);
    await assert.rejects(create(originalKey,plan),{code:'42501'});
    await client.query('reset role');
    assert.equal(await scalar('select count(*)::int from public.schedule_creation_receipts where child_id=$1',[child]),0);
    assert.equal(await scalar('select count(*)::int from public.schedule_creation_receipts where template_id=$1',[siblingTemplate]),1);
    await client.query('delete from auth.users where id=$1',[member]);
    assert.equal(await scalar('select count(*)::int from public.schedule_creation_receipts where owner_id=$1',[member]),0);
    assert.equal(await scalar('select id from public.task_templates where id=$1',[siblingTemplate]),siblingTemplate);
    await auth();
  });
}
