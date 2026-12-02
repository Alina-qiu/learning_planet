import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {RENDERER_VERSION} from '../supabase/functions/_shared/worksheet_pdf.mjs';

export async function worksheetVersionCases({client,scalar,login,denied,check,otherUid}) {
  const user=randomUUID(), auth=()=>login(user,'worksheet-version');
  await client.query('reset role');
  await client.query('insert into auth.users values($1,$2)',[user,'worksheet-version@example.test']);
  await auth();await scalar("select public.onboard_family('PDF','Asia/Shanghai','Child',1::smallint)");
  const family=await scalar('select id from public.families where owner_user_id=$1',[user]);
  const child=await scalar('select id from public.children where family_id=$1',[family]);
  await scalar("select public.set_parent_pin($1,'2468')",[family]);
  await scalar("select public.verify_parent_pin($1,'2468')",[family]);
  const question=await scalar('select public.save_review_question($1,$2)',[child,
    {kind:'question',subject:'math',prompt:'12 + 8 = ?',answers:['20'],explanation:'Frozen answer'}]);
  const create=()=>scalar('select public.request_worksheet($1,$2,$3,$4)',[child,[question],{},randomUUID()]);
  const row=id=>scalar('select to_jsonb(j) from public.worksheet_jobs j where id=$1',[id]);
  const claim=id=>scalar('select public.claim_worksheet($1)',[id]);
  async function admin(sql,args) {
    await client.query('reset role');
    try {return await client.query(sql,args);} finally {await auth();}
  }
  async function trusted() {
    await client.query('reset role');
    await scalar("select set_config('request.jwt.claims',$1,false)",[JSON.stringify({role:'service_role'})]);
    await client.query('set role service_role');
  }
  const result=version=>({pages:1,byte_size:6000000,sha256:'b'.repeat(64),renderer_version:version});
  const finish=(id,token,version)=>client.query('select public.finish_worksheet($1,$2,$3)',[id,token,result(version)]);
  async function object(path) {
    await admin("insert into storage.objects(bucket_id,name) values('worksheets',$1)",[path]);
  }

  await check('new worksheet version matches the actual renderer and completion still rejects mismatched results',async()=>{
    const id=await create();assert.equal((await row(id)).renderer_version,RENDERER_VERSION);
    const lease=await claim(id);await object(lease.pdf_path);await trusted();
    await denied('select public.finish_worksheet($1,$2,$3)',[id,lease.lease_token,result('a4-v2')]);
    await finish(id,lease.lease_token,RENDERER_VERSION);
    await auth();assert.equal((await row(id)).status,'ready');
  });
  for(const state of ['queued','failed']) {
    await check(`legacy ${state} worksheet upgrades only when claimed and preserves its frozen snapshot`,async()=>{
      const id=await create();
      await admin("update public.worksheet_jobs set renderer_version='a4-v2',status=$2,error_code='PDF_GENERATION_FAILED' where id=$1",[id,state]);
      const before=await row(id), lease=await claim(id), after=await row(id);
      assert.equal(lease.status,'claimed');assert.equal(after.renderer_version,RENDERER_VERSION);
      assert.equal(after.attempts,before.attempts+1);assert.equal(after.error_code,null);
      assert.deepEqual(after.question_ids,before.question_ids);assert.deepEqual(after.config,before.config);
      assert.equal(after.pdf_path,before.pdf_path);assert.equal(after.created_at,before.created_at);
      assert.equal(after.expires_at,before.expires_at);assert.equal(lease.snapshot.items[0].prompt,'12 + 8 = ?');
      assert.deepEqual(lease.snapshot.items[0].accepted_answers,['20']);
    });
  }
  for (const previous of ['a4-v2', 'a4-v3', 'a4-v4']) {
    await check(`active ${previous} lease can finish with its original renderer and ready PDFs remain unchanged`,async()=>{
      const id=await create(), lease=await claim(id);
      await admin('update public.worksheet_jobs set renderer_version=$2 where id=$1',[id,previous]);
      const running=await row(id);assert.equal((await claim(id)).status,'running');
      assert.deepEqual(await row(id),running);
      await object(lease.pdf_path);await trusted();await finish(id,lease.lease_token,previous);await auth();
      const ready=await row(id);assert.equal((await claim(id)).status,'ready');assert.deepEqual(await row(id),ready);
      assert.equal(ready.renderer_version,previous);assert.equal(ready.attempts,1);
    });
  }
  await check('expired legacy lease upgrades on reclaim and rejects the previous worker token',async()=>{
    const id=await create(), old=await claim(id);
    await admin("update public.worksheet_jobs set renderer_version='a4-v2',lease_until=now()-interval '1 second' where id=$1",[id]);
    const fresh=await claim(id);assert.notEqual(fresh.lease_token,old.lease_token);
    assert.equal((await row(id)).renderer_version,RENDERER_VERSION);
    await object(fresh.pdf_path);await trusted();
    await denied('select public.finish_worksheet($1,$2,$3)',[id,old.lease_token,result('a4-v2')]);
    await finish(id,fresh.lease_token,RENDERER_VERSION);await auth();assert.equal((await row(id)).attempts,2);
  });
  await check('unauthorized claims cannot upgrade legacy jobs while trusted dispatch can',async()=>{
    const id=await create();await admin("update public.worksheet_jobs set renderer_version='a4-v2' where id=$1",[id]);
    const before=await row(id);await login(otherUid);await denied('select public.claim_worksheet($1)',[id]);
    await auth();await scalar('select public.revoke_parent_authorization($1)',[family]);
    await denied('select public.claim_worksheet($1)',[id]);await scalar("select public.verify_parent_pin($1,'2468')",[family]);
    assert.deepEqual(await row(id),before);
    await trusted();assert.equal((await claim(id)).status,'claimed');await auth();
    assert.equal((await row(id)).renderer_version,RENDERER_VERSION);
  });
  await check('expired worksheets remain unavailable without changing version or retention',async()=>{
    const id=await create();
    await admin("update public.worksheet_jobs set renderer_version='a4-v2',expires_at=now()-interval '1 second' where id=$1",[id]);
    const before=await row(id);await denied('select public.claim_worksheet($1)',[id]);assert.deepEqual(await row(id),before);
  });
  await check('child worksheet snapshots contain only ordered public prompts and preserve the independent parent scope',async()=>{
    const adult=await create(), id=randomUUID(), wrongId=randomUUID();
    const make=(key,ids=[question])=>scalar('select public.request_child_worksheet($1,$2,$3)',[child,ids,key]);
    const read=(key,which=child)=>scalar('select public.read_child_worksheet($1,$2)',[which,key]);
    await scalar('select public.revoke_parent_authorization($1)',[family]);
    assert.equal(await make(id),id);
    assert.equal(await make(id),id);
    assert.equal((await read(id)).status,'queued');
    assert.deepEqual((await client.query('select id from public.worksheet_jobs where id=$1',[id])).rows,[]);
    await denied('select public.read_child_worksheet($1,$2)',[child,adult]);
    await denied('select public.read_child_worksheet($1,$2)',[wrongId,id]);
    await denied('select public.request_child_worksheet($1,$2,$3)',[child,[question],adult]);
    await denied('select public.request_child_worksheet($1,$2,$3)',[child,[question,question],wrongId]);
    await denied('select public.request_child_worksheet($1,$2,$3)',[child,Array.from({length:101},()=>randomUUID()),wrongId]);
    await denied('select public.request_child_worksheet($1,$2,$3)',[child,[question,wrongId],wrongId]);
    await denied('select public.claim_child_worksheet_job($1,$2,$3)',[child,id,user]);
    await denied('select public.claim_worksheet($1)',[adult]);
    await login(otherUid); await denied('select public.read_child_worksheet($1,$2)',[child,id]);
    await trusted();
    assert.deepEqual((await client.query('select accepted_answers,explanation from public.worksheet_items where worksheet_id=$1',[id])).rows,
      [{accepted_answers:[],explanation:''}]);
    assert.equal((await client.query('select id from public.worksheet_jobs where id=$1',[wrongId])).rowCount,0);
    await denied('select public.claim_child_worksheet_job($1,$2,$3)',[child,adult,user]);
    await denied('select public.claim_child_worksheet_job($1,$2,$3)',[child,id,otherUid]);
    const lease=await scalar('select public.claim_child_worksheet_job($1,$2,$3)',[child,id,user]);
    assert.equal(lease.snapshot.config.pinyin_mode,'word_to_pinyin');
    assert.equal(lease.snapshot.config.include_answers,false);
    assert.equal(lease.snapshot.config.include_explanations,false);
    assert.deepEqual(lease.snapshot.items[0].accepted_answers,[]);
    await scalar('select public.finish_worksheet($1,$2,$3)',[id,lease.lease_token,{error_code:'PDF_UPLOAD_FAILED'}]);
    const retry=await scalar('select public.claim_child_worksheet_job($1,$2,$3)',[child,id,user]);
    assert.equal(retry.status,'claimed');
    assert.notEqual(retry.lease_token,lease.lease_token);
    assert.deepEqual(retry.snapshot,lease.snapshot);
    await auth();await scalar("select public.verify_parent_pin($1,'2468')",[family]);
    assert.equal((await claim(adult)).snapshot.items[0].explanation,'Frozen answer');
    await admin("update public.worksheet_jobs set expires_at=now()-interval '1 second' where id=$1",[id]);
    await denied('select public.read_child_worksheet($1,$2)',[child,id]);
  });
  await check('all active child worksheet states enforce question-only configuration; only a scrubbed deleted tombstone is permitted',async()=>{
    const id=randomUUID();
    await scalar('select public.request_child_worksheet($1,$2,$3)',[child,[question],id]);
    const violation={code:'23514',constraint:'worksheet_child_config'};
    for(const state of ['queued','running','ready','failed','deleting']) {
      await assert.rejects(admin("update public.worksheet_jobs set status=$2,config='{}',question_ids='{}' where id=$1",[id,state]),violation);
      await assert.rejects(admin("update public.worksheet_jobs set status=$2,config=config||'{\"include_answers\":true}'::jsonb where id=$1",[id,state]),violation);
    }
    assert.equal((await row(id)).status,'queued');
    const cleanup=randomUUID();
    assert.equal(await scalar("select public.request_worksheet_cleanup($1,$2,'永久删除')",[id,cleanup]),cleanup);
    await trusted();
    const lease=await scalar('select public.claim_cleanup_job($1,8)',[cleanup]);
    assert.equal(lease.status,'claimed');
    await scalar("select public.confirm_cleanup_batch('cleanup',$1,$2,0,$3)",[cleanup,lease.lease_token,JSON.stringify(lease.manifest)]);
    await scalar('select public.finish_cleanup_job($1,$2)',[cleanup,lease.lease_token]);
    await auth();
    const deleted=await row(id);
    assert.deepEqual([deleted.status,deleted.config,deleted.question_ids,deleted.sha256,deleted.byte_size,deleted.pages],['deleted',{},[],null,null,null]);
    for(const field of ["config='{\"child_copy\":true}'","question_ids=array[gen_random_uuid()]","sha256=repeat('a',64)","byte_size=1","pages=1"]) {
      await assert.rejects(admin(`update public.worksheet_jobs set ${field} where id=$1`,[id]),violation);
    }
    assert.deepEqual(await row(id),deleted);
  });
  await check('same-key replay for deleting, deleted and expired child PDFs is terminal, isolated by family, with no replacement job',async()=>{
    const request='select public.request_child_worksheet($1,$2,$3)';
    const id=randomUUID(), expired=randomUUID(), cleanup=randomUUID(), missing=randomUUID();
    const args=key=>[child,[question],key];
    assert.equal(await scalar(request,args(id)),id);
    assert.equal(await scalar(request,args(expired)),expired);
    await admin("update public.worksheet_jobs set expires_at=now()-interval '1 second' where id=$1",[expired]);
    await scalar("select public.request_worksheet_cleanup($1,$2,'永久删除')",[id,cleanup]);
    await scalar('select public.revoke_parent_authorization($1)',[family]);
    await assert.rejects(client.query(request,args(id)),{code:'PT410'});
    await assert.rejects(client.query(request,args(expired)),{code:'PT410'});
    await assert.rejects(client.query(request,[child,[randomUUID()],missing]),{code:'PT410'});

    const foreign=randomUUID();
    await admin('insert into auth.users values($1,$2)',[foreign,'other-pdf-family@example.test']);
    await login(foreign);
    const otherFamily=await scalar("select public.onboard_family('Another family','Asia/Shanghai','Sibling',1::smallint)");
    const otherChild=await scalar('select id from public.children where family_id=$1',[otherFamily]);
    await scalar("select public.set_parent_pin($1,'2468')",[otherFamily]);
    await scalar("select public.verify_parent_pin($1,'2468')",[otherFamily]);
    const otherQuestion=await scalar('select public.save_review_question($1,$2)',[otherChild,
      {kind:'question',subject:'math',prompt:'Another family question',answers:['1']}]);
    await scalar('select public.revoke_parent_authorization($1)',[otherFamily]);
    await assert.rejects(client.query(request,args(expired)),{code:'42501'});
    await assert.rejects(client.query('select public.read_child_worksheet($1,$2)',[otherChild,id]),{code:'42501'});
    await assert.rejects(client.query(request,[otherChild,[otherQuestion],expired]),{code:'P0001'});

    await trusted();
    const lease=await scalar('select public.claim_cleanup_job($1,8)',[cleanup]);
    await scalar("select public.confirm_cleanup_batch('cleanup',$1,$2,0,$3)",[cleanup,lease.lease_token,JSON.stringify(lease.manifest)]);
    await scalar('select public.finish_cleanup_job($1,$2)',[cleanup,lease.lease_token]);
    await auth();
    await assert.rejects(client.query(request,args(id)),{code:'PT410'});
    await assert.rejects(client.query('select public.read_child_worksheet($1,$2)',[child,id]),{code:'42501'});
    await trusted();
    await assert.rejects(client.query('select public.claim_child_worksheet_job($1,$2,$3)',[child,id,user]),{code:'42501'});
    assert.deepEqual((await client.query('select id,status,attempts from public.worksheet_jobs where id=any($1::uuid[]) order by status',[[id,expired,missing]])).rows,
      [{id,status:'deleted',attempts:0},{id:expired,status:'queued',attempts:0}]);
    assert.equal(await scalar('select count(*)::int from public.worksheet_items where worksheet_id=$1',[id]),0);
    assert.equal(await scalar("select count(*)::int from public.audit_logs where action='worksheet.child_request' and target_id=any($1::text[])",[[id,expired,missing]]),2);
    await auth();await scalar("select public.verify_parent_pin($1,'2468')",[family]);
  });
  await check('child and parent worksheets share the daily cap while replaying an existing child request consumes no slot',async()=>{
    const total=Number(await scalar('select count(*) from public.worksheet_jobs where owner_id=$1',[user]));
    assert.ok(total>0 && total<50);
    await scalar('select public.revoke_parent_authorization($1)',[family]);
    const createChild=id=>scalar('select public.request_child_worksheet($1,$2,$3)',[child,[question],id]);
    await client.query('begin');
    try {
      let last;
      for(let n=total;n<50;n++) {last=randomUUID();await createChild(last);}
      assert.equal(await createChild(last),last);
      await assert.rejects(createChild(randomUUID()),/50/);
    } finally {await client.query('rollback');}
  });
}
