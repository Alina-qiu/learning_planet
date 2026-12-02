import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {daytimeReviewZone} from './fixtures/review_generation.mjs';

export async function reviewRewardStatementCases({client,scalar,login,denied,check}) {
  const user=randomUUID(), outsider=randomUUID();
  await client.query('reset role');
  for (const id of [user,outsider]) await client.query('insert into auth.users values($1,$2)',[id,id+'@example.test']);
  const zone=await daytimeReviewZone(scalar);
  const auth=()=>login(user,'review-statement');
  await auth();
  const family=await scalar("select public.onboard_family('Review receipts',$1,'Child',2::smallint)",[zone]);
  await scalar("select public.set_parent_pin($1,'2468')",[family]);
  const pin=()=>scalar("select public.verify_parent_pin($1,'2468')",[family]);
  await pin();
  const rpc='select public.review_reward_statement($1,$2)';
  const read=(f,id)=>scalar(rpc,[f.child,id]);
  const page=(f)=>scalar("select public.economy_page($1,$2,'ledger')",[f.child,family]);
  const snapshot=f=>scalar('select public.economy_snapshot($1,$2)',[f.child,family]);
  const wallet=f=>scalar('select to_jsonb(w) from public.wallets w where child_id=$1',[f.child]);

  async function finishReview(limit,policy=2) {
    const child=await scalar("select public.create_child($1,'Test child',2::smallint)",[family]);
    await scalar('select public.set_daily_coin_limit($1,$2)',[child,limit]);
    const stems=['First snapshot','Second snapshot','Third snapshot'];
    const questions=[];
    for (const prompt of stems) {
      questions.push(await scalar('select public.save_review_question($1,$2)',[child,
        {kind:'question',subject:'math',prompt,answers:['4']}]));
    }
    await client.query('reset role');
    await client.query("update public.wrong_questions set review_step=4,review_due_at=now()-interval '1 minute' where child_id=$1",[child]);
    await auth();
    const task=await scalar('select public.generate_daily_wrong_review_task($1)',[child]);
    if (policy===1) {
      await client.query('reset role');
      await client.query('update public.task_instances set review_reward_policy=1 where id=$1',[task]);
      await client.query("update public.task_review_items set reward_status='legacy',reward_stage=null,review_step_snapshot=null where task_instance_id=$1",[task]);
      await auth();
    }
    await scalar('select public.start_task($1)',[task]);
    for (const question of questions) {
      const answer=policy===1 && question===questions[1]?'wrong':'4';
      await scalar('select public.submit_review_answer($1,$2,$3,$4)',[task,question,answer,randomUUID()]);
    }
    const f={task,child};
    const rows=(await page(f)).items.filter(row=>row.source_id===task && row.source_type==='task_completion');
    assert.equal(rows.length,2);
    return {...f,stems,questions,coin:rows.find(r=>r.asset_type==='coin').id,xp:rows.find(r=>r.asset_type==='xp').id};
  }
  const f=await finishReview(50);
  const pending=await scalar("select id from public.pending_coin_awards where source_type='task_completion' and source_id=$1",[f.task]);
  const owed={earned_coins:120,earned_xp:90,credited_coins:50,credited_xp:90,pending_coins:70,rejected_coins:0};
  await check('both review income rows open one original three-question statement with the cap applied once',async()=>{
    const before=await wallet(f);
    const first=(await snapshot(f)).pages.ledger;
    assert.deepEqual(first.items.filter(r=>r.review_task_id===f.task).map(r=>r.id).sort(),[f.coin,f.xp].sort());
    const direct=(await page(f)).items;
    for (const row of direct.filter(r=>[f.coin,f.xp].includes(r.id))) {
      assert.equal(row.review_task_id,f.task);
      await client.query('begin read only');
      try {
        const result=await read(f,row.id);
        assert.deepEqual([result.owner_id,result.family_id,result.child_id,result.family_timezone],[user,family,f.child,zone]);
        assert.deepEqual(result.entry,{id:row.id,asset_type:row.asset_type,source_type:'task_completion',source_id:f.task,amount:row.amount});
        assert.equal(result.task.id,f.task);
        assert.deepEqual(result.totals,owed);
        assert.deepEqual(result.items.map(r=>r.sequence),[1,2,3]);
        assert.deepEqual(result.items.map(r=>r.prompt).sort(),f.stems);
        for (const item of result.items) {
          assert.deepEqual([item.result,item.review_step_snapshot,item.reward_coins,item.reward_xp,item.reward_status],[true,4,40,30,'awarded']);
          assert.ok(!('accepted_answers' in item) && !('answer_text' in item));
        }
      } finally {await client.query('rollback');}
    }
    assert.deepEqual(await wallet(f),before);
  });
  await check('approving excess updates one statement from all three ledger entries, unaffected by unrelated income or replay',async()=>{
    await scalar("select public.decide_pending_coins($1,true,'Confirmed')",[pending]);
    await scalar("select public.decide_pending_coins($1,true,'Confirmed')",[pending]);
    await scalar("select public.adjust_wallet($1,20,7,'Independent adjustment',$2)",[f.child,randomUUID()]);
    const rows=(await page(f)).items;
    const approval=rows.find(r=>r.source_type==='coin_approval' && r.source_id===pending);
    assert.equal(approval.review_task_id,f.task);
    assert.ok(rows.filter(r=>r.source_type==='parent_adjustment').every(r=>!('review_task_id' in r)));
    for (const id of [approval.id,f.coin,f.xp]) {
      const statement=await read(f,id);
      assert.deepEqual(statement.totals,{...owed,credited_coins:120,pending_coins:0});
      assert.equal(statement.task.id,f.task);
    }
    const adjustment=rows.find(r=>r.source_type==='parent_adjustment');
    await denied(rpc,[f.child,adjustment.id]);
  });
  await check('rejected excess stays distinct from pending or credited coins; legacy unrecorded item amounts remain unknown',async()=>{
    const old=await finishReview(0,1);
    const initial=await read(old,old.coin);
    assert.deepEqual(initial.totals,{earned_coins:10,earned_xp:13,credited_coins:0,credited_xp:13,pending_coins:10,rejected_coins:0});
    assert.equal(initial.task.review_reward_policy,1);
    assert.ok(initial.items.every(i=>i.reward_coins===null && i.reward_xp===null));
    assert.equal(initial.items.filter(i=>i.result===false).length,1);
    const award=await scalar('select id from public.pending_coin_awards where source_id=$1',[old.task]);
    await scalar("select public.decide_pending_coins($1,false,'Review later')",[award]);
    assert.deepEqual((await read(old,old.xp)).totals,{...initial.totals,pending_coins:0,rejected_coins:10});
    await denied(rpc,[f.child,old.xp]);
  });
  await check('review statements require the same family, child and current parent session',async()=>{
    await denied(rpc,[f.child,randomUUID()]);
    await login(user,'unverified-device');
    await denied(rpc,[f.child,f.coin]);
    await auth();
    await scalar('select public.revoke_parent_authorization($1)',[family]);
    await denied(rpc,[f.child,f.xp]);
    await login(outsider,'other-family');
    await denied(rpc,[f.child,f.xp]);
    for (const role of ['anon','service_role']) {
      await client.query('reset role');
      await client.query('set role '+role);
      await denied(rpc,[f.child,f.coin]);
    }
    await auth();
    await pin();
  });
}
