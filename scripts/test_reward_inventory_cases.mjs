import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {setTimeout as delay} from 'node:timers/promises';
import pg from 'pg';

export async function rewardInventoryCases({client,scalar,login,denied,check,otherUid}) {
  const user=randomUUID();
  await client.query('reset role');await client.query('insert into auth.users values($1,$2)',[user,'inventory@example.test']);
  const auth=()=>login(user,'inventory-session');await auth();
  await client.query("select public.onboard_family('Inventory family','Pacific/Kiritimati','First',1::smallint)");
  const family=await scalar('select id from public.families where owner_user_id=$1',[user]);
  await client.query("select public.set_parent_pin($1,'3579')",[family]);await client.query("select public.verify_parent_pin($1,'3579')",[family]);
  const createChild=async name=>{
    const child=await scalar('select public.create_child($1,$2,1::smallint)',[family,name]);
    await client.query("select public.adjust_wallet($1,10000,1000,'test balance',$2,true)",[child,randomUUID()]);return child;
  };
  const a=await createChild('A'),b=await createChild('B');
  const config={title:'Book',cost:20,rules:'Choose together',minimum_level:1,stock_total:null,quota_period:'none',quota_limit:null};
  const reward=patch=>scalar('select public.save_reward($1,$2)',[family,{...config,...patch}]);
  const row=id=>scalar('select to_jsonb(r) from public.rewards r where id=$1',[id]);
  const edit=async(id,patch)=>{const r=await row(id);return scalar('select public.save_reward($1,$2,$3)',[family,{...r,expected_version:r.version,...patch},id]);};
  const request=async(kid,id,key=randomUUID())=>scalar('select public.request_reward($1,$2,$3,$4)',[kid,id,key,(await row(id)).version]);
  const change=(id,op)=>client.query('select public.transition_redemption($1,$2,$3)',[id,op,'Confirmed by parent']);
  const catalog=kid=>scalar('select public.reward_catalog($1)',[kid]);
  const item=async(kid,id)=>(await catalog(kid)).items.find(r=>r.id===id);
  let limited,claimA,claimB;
  await check('reward availability requires real zoned timestamps and a positive window; one-sided and open dates remain valid', async () => {
    const from = '2028-02-29T18:00:00.123456+08:00';
    const equal = '2028-02-29T10:00:00.123456Z';
    for (const invalid of ['2027-02-29T10:00Z','2028-02-30T10:00Z','2028-02-29T10:00','2028-02-29T24:00Z','2028-02-29T10:00+08:60','infinity']) {
      await assert.rejects(reward({available_from:invalid}), {code:/^2200[78]$/});
    }
    for (const active of [true,false]) {
      await assert.rejects(reward({available_from:from, available_until:equal, active}), /结束时间必须晚于开放时间/);
    }
    const id = await reward({available_from:from});
    assert.equal(await scalar('select available_from=$2::timestamptz from public.rewards where id=$1', [id,equal]), true);
    await assert.rejects(edit(id, {available_until:'2028-02-29T10:00Z'}), /结束时间必须晚于开放时间/);
    await edit(id, {available_until:'2028-02-29T10:00:00.123457Z'});
    await edit(id, {available_from:null});
    assert.equal((await row(id)).available_from, null);
    await edit(id, {available_until:null});
    assert.equal((await row(id)).available_until, null);
  });
  await check('inventory configuration validates bounds and paired quotas, requires PIN and preserves legacy defaults',async()=>{
    const unlimited=await reward({});assert.equal((await row(unlimited)).stock_total,null);
    const empty=await reward({stock_total:0});assert.equal((await item(a,empty)).can_request,false);
    await denied('select public.request_reward($1,$2,$3,1)',[a,empty,randomUUID()]);
    for(const patch of [{stock_total:-1},{stock_total:1000001},{quota_period:'day'},{quota_period:'none',quota_limit:1},{quota_period:'year',quota_limit:2},{quota_period:'week',quota_limit:0},{quota_period:null}]) {
      await denied('select public.save_reward($1,$2)',[family,{...config,...patch}]);
    }
    await login(user,'without-pin');await denied('select public.save_reward($1,$2)',[family,config]);await auth();
    limited=await reward({stock_total:2,quota_period:'week',quota_limit:1});
    const legacy={title:'Renamed',cost:20};await scalar('select public.save_reward($1,$2,$3)',[family,legacy,limited]);
    assert.equal((await row(limited)).stock_total,2);assert.equal((await row(limited)).quota_period,'week');
    await denied('select public.save_reward($1,$2,$3)',[family,{...config,stock_total:9},limited]);
    await denied('update public.rewards set stock_total=999 where id=$1',[limited]);
    await denied('update public.rewards set stock_fulfilled=0 where id=$1',[limited]);
  });
  await check('siblings share reservations, child quotas are independent and UUID replay does not reserve twice',async()=>{
    const key=randomUUID();claimA=await request(a,limited,key);
    const first=await item(a,limited);assert.equal(first.stock_available,1);assert.equal(first.quota_remaining,0);
    await denied('select public.request_reward($1,$2,$3,$4)',[a,limited,randomUUID(),(await row(limited)).version]);
    assert.equal((await item(b,limited)).quota_remaining,1);
    claimB=await request(b,limited);assert.equal((await item(a,limited)).stock_available,0);
    assert.equal(await request(a,limited,key),claimA);
    await denied('select public.request_reward($1,$2,$3,$4)',[b,limited,key,(await row(limited)).version]);
    assert.equal(await scalar('select count(*)::int from public.redemptions where reward_id=$1',[limited]),2);
    assert.equal(await scalar("select count(*)::int from public.ledger_entries where source_id=any($1) and source_type='redemption_freeze'",[[claimA,claimB]]),2);
  });
  await check('fulfillment consumes inventory once while refunds release stock and quota without changing XP',async()=>{
    await change(claimA,'approve');await change(claimA,'fulfill');await change(claimA,'fulfill');
    assert.equal((await row(limited)).stock_fulfilled,1);
    assert.equal((await item(a,limited)).stock_available,0);assert.equal((await item(a,limited)).quota_remaining,0);
    await change(claimB,'cancel');await change(claimB,'cancel');
    assert.equal((await item(b,limited)).stock_available,1);assert.equal((await item(b,limited)).quota_remaining,1);
    const rejected=await request(b,limited);await change(rejected,'reject');await change(rejected,'reject');
    assert.equal((await item(b,limited)).stock_available,1);
    assert.equal(await scalar('select coin_balance from public.wallets where child_id=$1',[b]),10000);
    assert.equal(await scalar('select xp from public.wallets where child_id=$1',[a]),1000);
    await denied('select public.save_reward($1,$2,$3)',[family,{...await row(limited),expected_version:(await row(limited)).version,stock_total:0},limited]);
  });
  await check('a purchase uses its acceptance time for the sale window, quota day, freeze and approval deadline', async () => {
    await client.query('begin');
    try {
      // Establish a transaction before the sale changes, as when a request waits
      // on inventory. Both timestamps come from this test database.
      await client.query("select pg_sleep(0.02)");
      const boundary = await scalar('select clock_timestamp()::text');
      const closed = await reward({available_until:boundary, stock_total:1});
      await client.query('savepoint closed_purchase');
      await assert.rejects(request(a,closed), /奖励不可用/);
      await client.query('rollback to savepoint closed_purchase');
      assert.equal(await scalar('select count(*)::int from public.redemptions where reward_id=$1',[closed]),0);
      const open = await reward({available_from:boundary, stock_total:1, quota_period:'day', quota_limit:1});
      const key = randomUUID();
      const id = await request(a,open,key);
      const proof = await scalar(`select d.created_at>=$2::timestamptz and d.created_at=l.created_at
        and d.expires_at=d.created_at+interval '7 days' and d.requested_on=(d.created_at at time zone f.timezone)::date
        and d.requested_on=(d.reward_limits->>'requested_on')::date from public.redemptions d
        join public.rewards r on r.id=d.reward_id join public.families f on f.id=r.family_id
        join public.ledger_entries l on l.source_id=d.id and l.source_type='redemption_freeze' where d.id=$1`,[id,boundary]);
      assert.equal(proof,true);
      await edit(open,{active:false});
      assert.equal(await request(a,open,key),id);
      assert.equal(await scalar("select count(*)::int from public.ledger_entries where source_id=$1 and source_type='redemption_freeze'",[id]),1);
    } finally { await client.query('rollback'); }
  });
  await check('expiry of requested and approved claims releases capacity once through normal wallet reads and maintenance',async()=>{
    const id=await reward({stock_total:2,quota_period:'lifetime',quota_limit:1});
    const first=await request(a,id),second=await request(b,id);await change(second,'approve');
    await client.query('reset role');await client.query("update public.redemptions set expires_at=now()-interval '1 second' where id=any($1)",[[first,second]]);await auth();
    await scalar('select public.wallet_overview($1)',[a]);assert.equal((await item(a,id)).stock_available,1);
    await client.query('reset role');await client.query("select set_config('request.jwt.claims','{\"role\":\"service_role\",\"marker\":\"inventory\"}',false)");await client.query('set role service_role');
    await scalar('select public.run_reward_maintenance()');assert.equal(await scalar('select public.run_reward_maintenance()'),0);
    assert.equal(JSON.parse(await scalar("select current_setting('request.jwt.claims')")).marker,'inventory');await auth();
    const available=await item(b,id);assert.equal(available.stock_available,2);assert.equal(available.quota_remaining,1);
    assert.equal(await scalar("select count(*)::int from public.ledger_entries where source_id=any($1) and source_type='redemption_refund'",[[first,second]]),2);
  });
  await check('family dates stamp requests and day week month lifetime quotas handle boundaries and leap years',async()=>{
    for(const [period,day,start,next,previous] of [
      ['day','2026-12-31','2026-12-31','2027-01-01','2026-12-30'],
      ['week','2027-01-03','2026-12-28','2027-01-04','2026-12-27'],
      ['month','2028-02-29','2028-02-01','2028-03-01','2028-01-31'],
      ['lifetime','2028-02-29','2028-02-01',null,'2000-01-01'],
    ]) {
      const id=await reward({quota_period:period,quota_limit:3});
      const x=await request(a,id),y=await request(a,id);
      assert.equal(await scalar('select requested_on::text from public.redemptions where id=$1',[x]),await scalar('select public.family_today($1)',[a]));
      await client.query('reset role');await client.query('update public.redemptions set requested_on=$2 where id=$1',[x,start]);await client.query('update public.redemptions set requested_on=$2 where id=$1',[y,previous]);
      const capacity=await scalar('select public.reward_capacity($1,$2,$3)',[id,a,day]);
      assert.equal(capacity.quota_used,period==='lifetime'?2:1);assert.equal(capacity.quota_resets_on,next);
      if(next)assert.equal((await scalar('select public.reward_capacity($1,$2,$3)',[id,a,next])).quota_used,0);
      await auth();await change(x,'cancel');await change(y,'cancel');
    }
  });
  await check('editing quotas and stock protects existing snapshots and reservations and supports deliberate restocking',async()=>{
    const id=await reward({stock_total:2,quota_period:'month',quota_limit:2});
    const x=await request(a,id);await change(x,'approve');
    const snapshot=await scalar('select reward_limits from public.redemptions where id=$1',[x]);
    await edit(id,{quota_limit:1,cost:50,rules:'new rule'});
    assert.equal(await scalar("select count(distinct details->'after'->>'quota_limit')::int from public.audit_logs where action='reward.limits' and target_id=$1",[id]),2);
    assert.deepEqual(await scalar('select reward_limits from public.redemptions where id=$1',[x]),snapshot);
    assert.equal(await scalar('select frozen_amount from public.redemptions where id=$1',[x]),20);
    assert.equal((await item(a,id)).quota_remaining,0);
    await denied('select public.request_reward($1,$2,$3,1)',[b,id,randomUUID()]);
    await change(x,'fulfill');await edit(id,{stock_total:1});
    assert.equal((await item(b,id)).stock_available,0);
    await edit(id,{stock_total:2});assert.equal((await item(b,id)).stock_available,1);
    const y=await request(b,id);
    await denied('select public.save_reward($1,$2,$3)',[family,{...await row(id),expected_version:(await row(id)).version,stock_total:1},id]);
    await change(y,'cancel');
  });
  await check('two real sessions racing for last stock or child quota freeze only the winning request',async()=>{
    const peer=new pg.Client(client.connectionParameters);await peer.connect();
    try {
      await peer.query("select set_config('request.jwt.claims',$1,false)",[JSON.stringify({sub:user,role:'authenticated',session_id:'peer'})]);await peer.query('set role authenticated');
      for(const [patch,kid] of [[{stock_total:1},b],[{quota_period:'day',quota_limit:1},a]]) {
        const id=await reward(patch);
        const results=await Promise.allSettled([client.query('select public.request_reward($1,$2,$3,1)',[a,id,randomUUID()]),peer.query('select public.request_reward($1,$2,$3,1)',[kid,id,randomUUID()])]);
        assert.equal(results.filter(r=>r.status==='fulfilled').length,1);
        const claims=(await client.query('select id from public.redemptions where reward_id=$1',[id])).rows;
        assert.equal(claims.length,1);assert.equal(await scalar('select count(*)::int from public.ledger_entries where source_id=$1',[claims[0].id]),1);
      }
      const id=await reward({stock_total:1}),key=randomUUID();
      const results=await Promise.all([client.query('select public.request_reward($1,$2,$3,1)',[a,id,key]),peer.query('select public.request_reward($1,$2,$3,1)',[a,id,key])]);
      assert.equal(results[0].rows[0].request_reward,results[1].rows[0].request_reward);
      assert.equal((await item(a,id)).stock_reserved,1);
    } finally {await peer.end();}
  });
  await check('approval and fulfillment crossing the redemption deadline leave expired reservations refundable once', async () => {
    const child = await createChild('Deadline');
    const peer = new pg.Client(client.connectionParameters);
    await peer.connect();
    try {
      const claims = await scalar('select auth.jwt()');
      await peer.query("select set_config('request.jwt.claims',$1,false)", [JSON.stringify(claims)]);
      await peer.query('set role authenticated');
      await peer.query("set statement_timeout='15s'");
      const pid = (await peer.query('select pg_backend_pid() as pid')).rows[0].pid;
      for (const operation of ['approve', 'fulfill']) {
        const id = await reward({stock_total:1});
        const claim = await request(child,id);
        if (operation==='fulfill') await change(claim,'approve');
        await client.query('reset role');
        // The family lock serializes both approval and cleanup. Spending can
        // also wait for a concurrent transaction on this child's wallet.
        await peer.query('begin');
        await peer.query('select now()');
        if (operation==='fulfill') {
          await client.query("update public.redemptions set expires_at=clock_timestamp()+interval '1 second' where id=$1", [claim]);
        }
        await client.query('begin');
        let waiting;
        try {
          const lock = operation==='fulfill' ? 'wallet:'+child : 'reward-family:'+family;
          await client.query('select pg_advisory_xact_lock(hashtextextended($1,0))', [lock]);
          waiting = peer.query('select public.transition_redemption($1,$2,$3)', [claim,operation,'Parent review'])
            .then(() => null, error => error);
          const timeout = Date.now()+5000;
          while (!await scalar('select pg_backend_pid()=any(pg_blocking_pids($1))', [pid])) {
            assert.ok(Date.now()<timeout, 'The redemption must wait for the other session');
            await delay(10);
          }
          if (operation==='approve') {
            await client.query('update public.redemptions set expires_at=clock_timestamp() where id=$1',[claim]);
          } else {
            await client.query('select pg_sleep(greatest(0,extract(epoch from expires_at-clock_timestamp()))) from public.redemptions where id=$1',[claim]);
          }
          await client.query('commit');
          assert.match((await waiting)?.message ?? 'unexpected successful transition', /兑换已过期/);
        } finally {
          await client.query('rollback');
          if (waiting) await waiting;
          await peer.query('rollback');
          await auth();
        }
        assert.equal(await scalar('select public.expire_child_redemptions($1)', [child]),1);
        assert.equal(await scalar('select public.expire_child_redemptions($1)', [child]),0);
        assert.equal(await scalar('select status from public.redemptions where id=$1',[claim]),'expired');
        assert.deepEqual((await client.query('select source_type,amount,frozen_delta from public.ledger_entries where source_id=$1 order by source_type',[claim])).rows,
          [{source_type:'redemption_freeze',amount:-20,frozen_delta:20},{source_type:'redemption_refund',amount:20,frozen_delta:-20}]);
        const available = await item(child,id);
        assert.equal(available.stock_available,1);
        assert.equal(available.stock_fulfilled,0);
        const wallet = await scalar('select public.wallet_overview($1)',[child]);
        assert.deepEqual([wallet.coin_balance,wallet.frozen_balance,wallet.xp,wallet.reconciled],[10000,0,1000,true]);
      }
    } finally { await peer.end(); }
  });
  await check('a queued parent decision rechecks the PIN deadline and a queued sweep uses current server time', async () => {
    const child = await createChild('Late decision');
    const id = await reward({});
    const claim = await request(child,id);
    await client.query('begin');
    try {
      await client.query('reset role');
      await client.query('update public.parent_authorizations set expires_at=clock_timestamp() where family_id=$1 and user_id=$2',[family,user]);
      await auth();
      await assert.rejects(change(claim,'approve'), {code:'42501',message:'Parent authorization expired'});
    } finally { await client.query('rollback'); }
    await client.query('begin');
    try {
      await client.query('reset role');
      await client.query('update public.redemptions set expires_at=clock_timestamp() where id=$1',[claim]);
      await auth();
      assert.equal(await scalar('select public.expire_child_redemptions($1)',[child]),1);
      assert.equal(await scalar('select status from public.redemptions where id=$1',[claim]),'expired');
      assert.equal(await scalar(`select r.updated_at=l.created_at and r.updated_at=a.created_at
        from public.redemptions r join public.ledger_entries l on l.source_id=r.id and l.source_type='redemption_refund'
        join public.audit_logs a on a.target_id=r.id::text and a.action='redemption.expire' where r.id=$1`,[claim]),true);
      await client.query('commit');
    } finally { await client.query('rollback'); }
  });
  await check('deleting a child releases reservations but retains only aggregate consumed stock for fulfilled rewards',async()=>{
    const child=await createChild('Delete inventory'),id=await reward({stock_total:3});
    const fulfilled=await request(child,id);await change(fulfilled,'approve');await change(fulfilled,'fulfill');
    await request(child,id);await request(b,id);assert.equal((await item(b,id)).stock_available,0);
    const preview=await scalar('select public.preview_child_deletion($1)',[child]);
    await scalar("select public.request_child_deletion($1,$2,$3,'永久删除孩子')",[child,randomUUID(),preview.counts]);
    const after=await item(b,id);assert.equal(after.stock_fulfilled,1);assert.equal(after.stock_reserved,1);assert.equal(after.stock_available,1);
    assert.equal(await scalar('select count(*)::int from public.redemptions where child_id=$1',[child]),0);
  });
  await check('catalog paginates scoped availability and no caller may bypass limits through private base functions',async()=>{
    let offset=0;const all=[];
    do {const page=await scalar('select public.reward_catalog($1,$2,2)',[a,offset]);all.push(...page.items);offset=page.next_offset;} while(offset!==null);
    assert.equal(new Set(all.map(r=>r.id)).size,all.length);assert.equal(all.length,await scalar('select count(*)::int from public.rewards where family_id=$1',[family]));
    assert.ok(all.every(r=>r.family_id===family&&r.family_timezone==='Pacific/Kiritimati'));
    await denied('select public.reward_catalog($1,-1,10)',[a]);await denied('select public.reward_catalog($1,0,501)',[a]);
    await denied('select public.reward_capacity($1,$2,current_date)',[limited,a]);
    await denied('select public.request_reward_base($1,$2,$3,1)',[a,limited,randomUUID()]);
    await denied('select public.save_reward_base($1,$2)',[family,config]);
    await denied("select public.transition_redemption_base($1,'fulfill','bypass')",[claimA]);
    await login(otherUid);await assert.rejects(client.query('select public.reward_catalog($1)',[a]),{code:'42501'});
    await denied('select public.request_reward($1,$2,$3,1)',[a,limited,randomUUID()]);await auth();
  });
}
