import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';

export async function redemptionLedgerDetailsCases({client,scalar,login,denied,check}) {
  const user = randomUUID(), outsider = randomUUID();
  await client.query('reset role');
  for (const id of [user, outsider]) {
    await client.query('insert into auth.users values($1,$2)', [id,id+'@example.test']);
  }
  const auth = () => login(user,'ledger-parent');
  await auth();
  const family = await scalar("select public.onboard_family('Ledger history','Asia/Shanghai','Reader',2::smallint)");
  const child = await scalar('select id from public.children where family_id=$1', [family]);
  const pin = () => scalar("select public.verify_parent_pin($1,'2468')", [family]);
  await scalar("select public.set_parent_pin($1,'2468')", [family]);
  await pin();
  const sibling = await scalar("select public.create_child($1,'Sibling',2::smallint)", [family]);
  await scalar("select public.adjust_wallet($1,500,0,'Initial balance',$2)", [child,randomUUID()]);
  const readSql = 'select public.redemption_ledger_details($1,$2)';
  const detail = entry => scalar(readSql,[child,entry]);
  const page = (after, size) => scalar("select public.economy_page($1,$2,'ledger',$3,$4,$5,false)",
    [child,family,after?.created_at ?? null,after?.id ?? null,size]);
  const snapshot = () => scalar('select public.economy_snapshot($1,$2)', [child,family]);
  const rewards = [
    {title:'借一本书', rules:'自己选书', status:'fulfilled', settlement:'redemption_spend', reason:'已经借阅'},
    {title:'周末观影', rules:'一起选电影', status:'rejected', settlement:'redemption_refund', reason:'本周改期'},
  ];
  for (const reward of rewards) {
    reward.id = await scalar('select public.save_reward($1,$2)', [family,{title:reward.title,rules:reward.rules,cost:25}]);
    reward.request = await scalar('select public.request_reward($1,$2,$3,1)', [child,reward.id,randomUUID()]);
  }
  await scalar("select public.transition_redemption($1,'approve','同意借阅')",[rewards[0].request]);
  await scalar("select public.transition_redemption($1,'fulfill',$2)",[rewards[0].request,rewards[0].reason]);
  await scalar("select public.transition_redemption($1,'reject',$2)",[rewards[1].request,rewards[1].reason]);
  for (const reward of rewards) {
    const version = await scalar('select version from public.rewards where id=$1',[reward.id]);
    await scalar('select public.save_reward($1,$2,$3)', [family,
      {title:'新奖励名称', rules:'新的规则', cost:80, active:false, expected_version:version},reward.id]);
  }

  await check('ledger pages and first-page snapshots retain original reward titles and the exact redemption ID', async () => {
    const first = (await snapshot()).pages.ledger;
    const rows = [];
    let cursor = null;
    do {
      const next = await page(cursor,1);
      rows.push(...next.items);
      cursor = next.next_cursor;
    } while (cursor);
    assert.deepEqual(rows,first.items);
    for (const reward of rewards) {
      const entries = rows.filter(row => row.source_id === reward.request);
      assert.deepEqual(entries.map(row => row.source_type).sort(),['redemption_freeze',reward.settlement].sort());
      assert.ok(entries.every(row => row.reward_title === reward.title && !('idempotency_key' in row)));
    }
    assert.ok(rows.filter(row => row.source_type === 'parent_adjustment').every(row => !('reward_title' in row)));
  });

  await check('freeze, spend and refund drill down to their own historical request, snapshot terms and latest decision', async () => {
    for (const reward of rewards) {
      const entries = (await page(null,50)).items.filter(row => row.source_id === reward.request);
      for (const entry of entries) {
        await client.query('begin read only');
        try {
          const result = await detail(entry.id);
          assert.deepEqual([result.owner_id,result.family_id,result.child_id,result.family_timezone], [user,family,child,'Asia/Shanghai']);
          assert.deepEqual(result.entry, Object.fromEntries(['id','child_id','source_type','source_id','asset_type','amount',
            'frozen_delta','created_at'].map(key => [key,entry[key]])));
          const request = result.redemption;
          assert.deepEqual([request.id,request.child_id,request.reward_title,request.reward_rules,request.frozen_amount,
            request.status,request.decision_reason], [reward.request,child,reward.title,reward.rules,25,reward.status,reward.reason]);
          assert.ok(request.created_at && request.updated_at && request.expires_at);
          assert.equal(Boolean(request.fulfilled_at),reward.status === 'fulfilled');
          assert.ok(!('request_key' in request) && !('actor_id' in request));
        } finally { await client.query('rollback'); }
      }
    }
  });

  await check('source titles stay child-visible while exact redemption details require the current household PIN', async () => {
    const rows = (await page(null,50)).items;
    const entry = rows.find(row => row.source_type === 'redemption_freeze');
    const adjustment = rows.find(row => row.source_type === 'parent_adjustment');
    await denied(readSql,[sibling,entry.id]);
    await denied(readSql,[child,adjustment.id]);
    await denied(readSql,[child,randomUUID()]);
    await login(user,'ledger-second-session');
    await denied(readSql,[child,entry.id]);
    await auth();
    await scalar('select public.revoke_parent_authorization($1)',[family]);
    await denied(readSql,[child,entry.id]);
    assert.equal((await page(null,50)).items.find(row => row.id === entry.id).reward_title,entry.reward_title);
    await login(outsider,'unrelated');
    await denied(readSql,[child,entry.id]);
    for (const role of ['anon','service_role']) {
      await client.query('reset role');
      await client.query('set role '+role);
      await denied(readSql,[child,entry.id]);
    }
    await auth();
    await pin();
    assert.equal((await detail(entry.id)).redemption.id,entry.source_id);
  });

  await check('same-time historical entries on later pages resolve by ID, including unavailable or missing snapshots', async () => {
    await client.query('reset role');
    const historical = [];
    for (const title of ['绘本','电影',null]) {
      const request = await scalar(`insert into public.redemptions(child_id,reward_id,frozen_amount,reward_title,created_at)
        values($1,$2,25,$3,'2020-01-01T08:00Z') returning id`,[child,rewards[0].id,title]);
      historical.push({request,title,matched:true});
    }
    const other = await scalar(`insert into public.redemptions(child_id,reward_id,frozen_amount,reward_title)
      values($1,$2,25,'Sibling only') returning id`,[sibling,rewards[0].id]);
    historical.push({request:other,title:null,matched:false},{request:randomUUID(),title:null,matched:false});
    for (const row of historical) {
      row.entry = await scalar(`insert into public.ledger_entries(child_id,asset_type,amount,frozen_delta,source_type,source_id,idempotency_key,created_at)
        values($1,'coin',-25,25,'redemption_freeze',$2,$3,'2020-01-01T08:00Z') returning id`,[child,row.request,randomUUID()]);
    }
    await client.query(`insert into public.redemptions(child_id,reward_id,frozen_amount,reward_title)
      select $1,$2,25,'Recent '||n from generate_series(1,51) n`,[child,rewards[1].id]);
    await auth();
    const recent = (await snapshot()).pages.redemptions;
    assert.ok(recent.next_cursor && recent.items.every(item => historical.every(row => row.request !== item.id)));
    const entries = (await page(null,50)).items;
    for (const row of historical) {
      assert.equal(entries.find(item => item.id === row.entry).reward_title,row.title);
      const result = await detail(row.entry);
      assert.equal(result.entry.source_id,row.request);
      if (row.matched) {
        assert.equal(result.redemption.id,row.request);
        assert.equal(result.redemption.reward_title,row.title);
      } else {
        assert.equal(result.redemption,null);
      }
    }
  });
}
