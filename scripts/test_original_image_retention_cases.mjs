import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import pg from 'pg';

export async function originalImageRetentionCases({client, scalar, login, check}) {
  const owners = [randomUUID(), randomUUID()], families = [], children = [];
  await client.query('reset role');
  for (const owner of owners) {
    await client.query('insert into auth.users values($1,$2)', [owner, owner+'@example.test']);
  }
  for (const owner of owners) {
    await login(owner);
    const family = await scalar("select public.onboard_family('Image trial','UTC','A',2::smallint)");
    families.push(family);
    children.push(await scalar('select id from public.children where family_id=$1', [family]));
    await scalar("select public.set_parent_pin($1,'2468')", [family]);
  }
  const [red, blue] = families;
  const get = family => scalar('select public.get_original_image_retention($1)', [family]);
  const set = (family, days, version) => scalar('select public.set_original_image_retention($1,$2,$3)', [family,days,version]);
  const pin = family => scalar("select public.verify_parent_pin($1,'2468')", [family]);
  const scan = () => scalar('select public.enqueue_expired_original_images()');
  async function service() {
    await client.query('reset role');
    await client.query(`select set_config('request.jwt.claims','{"role":"service_role"}',false)`);
    await client.query('set role service_role');
  }
  await check('photo policy defaults to indefinite, is independent of AI and requires family PIN and admin for edits', async () => {
    await login(owners[0]); await assert.rejects(get(red), {code:'42501'}); await pin(red);
    assert.deepEqual(await get(red), {family_id:red,retention_days:null,version:0,can_edit:true});
    assert.deepEqual(await set(red,null,0), await get(red));
    await assert.rejects(set(red,1,0), {code:'22023'});
    await assert.rejects(get(blue), {code:'42501'});
    await assert.rejects(scan(), {code:'42501'});
    await assert.rejects(client.query('select * from public.expired_original_image_candidates'), {code:'42501'});
    await assert.rejects(client.query('update public.original_image_policies set days=30'), {code:'42501'});
    await client.query('reset role');
    await client.query("insert into public.family_members(family_id,user_id,role) values($1,$2,'parent')",[red,owners[1]]);
    await login(owners[1]); await pin(red);
    assert.equal((await get(red)).can_edit,false);
    await assert.rejects(set(red,30,0), {code:'42501'});
  });
  async function image(i, age, {saved=true} = {}) {
    const id = randomUUID(), question = saved ? randomUUID() : null;
    const original = families[i]+'/'+id+'/original.jpg', processed = families[i]+'/'+id+'/processed.jpg';
    if (saved) await client.query("insert into public.wrong_questions(id,child_id,subject,final_text) values($1,$2,'math','Trial stem')",
      [question,children[i]]);
    await client.query(`insert into public.question_ocr_drafts(id,child_id,owner_id,status,question_id,original_path,processed_path,created_at)
      values($1,$2,$3,$4,$5,$6,$7,now()-make_interval(days=>$8))`,
      [id,children[i],owners[i],saved?'saved':'manual',question,original,processed,age]);
    await client.query("insert into storage.objects(bucket_id,name) values('wrong-question-images',$1),('wrong-question-images',$2)",
      [original,processed]);
    return {id,question,original,processed};
  }
  await client.query('reset role');
  const photo = await image(0,31), newer = await image(0,29), pending = await image(0,700,{saved:false});
  const shared = await image(0,701), other = await image(1,400), legacy = await image(1,402,{saved:false});
  // A historical cross-variant alias must be protected even outside the owning family.
  await client.query('update public.question_ocr_drafts set processed_path=$2 where id=$1', [legacy.id,shared.original]);
  const generation = await scalar('select ai_generation from public.children where id=$1',[children[0]]);
  await check('older photos stay intact by default and changing or extending a policy only affects unqueued originals', async () => {
    await service(); assert.equal(await scan(),0);
    await login(owners[0]); await pin(red);
    assert.equal((await set(red,30,0)).version,1);
    await assert.rejects(set(red,90,0), {code:'PT409'});
    assert.equal((await set(red,365,1)).version,2);
    await service(); assert.equal(await scan(),0);
    await login(owners[0]); await pin(red); assert.equal((await set(red,30,2)).version,3);
    await login(owners[1]); await pin(blue);
    assert.equal((await set(blue,365,0)).retention_days,365);
  });
  await check('concurrent edit and deletion locks leave other households eligible and each photo is enqueued once', async () => {
    const peer = new pg.Client(client.connectionParameters);
    await peer.connect();
    try {
      await peer.query('begin');
      await peer.query('select 1 from public.original_image_policies where family_id=$1 for update',[red]);
      await service(); assert.equal(await scan(),1); assert.equal(await scan(),0);
      await peer.query('rollback');
      await peer.query('begin');
      await peer.query("select pg_advisory_xact_lock(hashtextextended('cleanup:' || $1::text,0))",[children[0]]);
      assert.equal(await scan(),0);
      await peer.query('rollback');
      await peer.query(`select set_config('request.jwt.claims','{"role":"service_role"}',false)`);
      await peer.query('set role service_role');
      const [first,second] = await Promise.all([scan(),peer.query('select public.enqueue_expired_original_images() as n')]);
      assert.equal(first+second.rows[0].n,1);
    } finally { await peer.end(); }
    await client.query('reset role');
    const jobs = (await client.query('select * from public.cleanup_jobs where family_id=any($1::uuid[]) order by family_id',[families])).rows;
    assert.equal(jobs.length,2);
    for (const [family, row, days] of [[red,photo,30],[blue,other,365]]) {
      const job = jobs.find(j => j.family_id===family);
      assert.equal(job.scope,'originals');
      assert.equal(job.original_retention_days,days);
      assert.deepEqual(job.question_ids,[row.question]); assert.deepEqual(job.draft_ids,[row.id]);
      assert.deepEqual(job.manifest,[{bucket:'wrong-question-images',path:row.original}]);
    }
    assert.equal(await scalar('select ai_generation from public.children where id=$1',[children[0]]),generation);
    for (const row of [newer,pending,shared,legacy]) {
      assert.deepEqual(await scalar('select jsonb_build_array(deleting,original_deleted_at) from public.question_ocr_drafts where id=$1',[row.id]),[false,null]);
    }
  });
  await check('trusted file completion requires physical proof and preserves processed files, questions and other originals', async () => {
    await login(owners[0]); await pin(red); assert.equal((await set(red,null,3)).version,4);
    await client.query('reset role');
    const id = await scalar('select id from public.cleanup_jobs where family_id=$1',[red]);
    await service();
    const claim = await scalar('select public.claim_cleanup_job($1)',[id]);
    const finish = () => scalar('select public.finish_cleanup_job($1,$2,null)',[id,claim.lease_token]);
    await assert.rejects(finish());
    // Only fixture Storage metadata is manipulated here. Storage API behavior has its own integration suite.
    await client.query('reset role'); await client.query("delete from storage.objects where bucket_id='wrong-question-images' and name=$1",[photo.original]);
    await service(); await finish(); assert.equal(await scan(),0);
    await client.query('reset role');
    assert.equal(await scalar("select status from public.cleanup_jobs where id=$1",[id]),'completed');
    assert.deepEqual(await scalar('select jsonb_build_array(deleting,original_deleted_at is not null,question_id) from public.question_ocr_drafts where id=$1',[photo.id]),[false,true,photo.question]);
    assert.equal(await scalar('select final_text from public.wrong_questions where id=$1',[photo.question]),'Trial stem');
    for (const path of [photo.processed,newer.original,shared.original,pending.original,other.original]) {
      assert.equal(await scalar("select count(*)::int from storage.objects where bucket_id='wrong-question-images' and name=$1",[path]),1);
    }
  });
  await login();
}
