import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {setTimeout as delay} from 'node:timers/promises';
import pg from 'pg';
import {daytimeReviewZone} from './fixtures/review_generation.mjs';

const confirmSql = "select public.request_question_cleanup_confirmed($1,$2,$3,$4,'永久删除',$5)";
const previewSql = 'select public.preview_question_cleanup($1,$2,$3)';
const worksheetSql = 'select public.request_worksheet($1,$2,$3,$4)';
const scopeChanged = {code: 'PT409', message: '清理范围已变化，请重新预览后确认'};

export async function questionCleanupConfirmationCases({client, scalar, login, denied, check}) {
  const user = randomUUID(), session = randomUUID();
  const signIn = () => login(user, session);
  await client.query('reset role');
  await client.query('insert into auth.users(id,email) values($1,$2)', [user, user + '@example.test']);
  await signIn();
  await client.query("select public.onboard_family('清理测试',$1,'测试',1::smallint)", [await daytimeReviewZone(scalar)]);
  const child = await scalar('select id from public.children limit 1');
  const family = await scalar('select family_id from public.children where id=$1', [child]);
  await scalar("select public.set_parent_pin($1,'1234')", [family]);
  await scalar("select public.verify_parent_pin($1,'1234')", [family]);
  const ids = [await scalar('select public.save_review_question($1,$2)', [
    child, {kind: 'question', subject: 'math', prompt: '2 + 2', answers: ['4']},
  ])];
  const preview = (scope, questions = ids) => scalar(previewSql, [child, scope, questions]);
  const confirm = (scope, questions, request, digest) => scalar(confirmSql, [child, scope, questions, request, digest]);
  try {
    await check('confirmation rejects an overlapping worksheet committed while the RPC waits; replay survives source deletion', async () => {
      await scalar(worksheetSql, [child, ids, {}, randomUUID()]);
      const before = await preview('questions');
      assert.equal(before.worksheets, 1);
      assert.match(before.preview_digest, /^[0-9a-f]{64}$/);
      const request = randomUUID();
      const peer = new pg.Client(client.connectionParameters);
      let open = false, pending;
      try {
        await peer.connect();
        await peer.query("select set_config('request.jwt.claims',$1,false)", [JSON.stringify(await scalar('select auth.jwt()'))]);
        await peer.query('set role authenticated');
        await peer.query("set statement_timeout = '15s'");
        const pid = (await peer.query('select pg_backend_pid() as id')).rows[0].id;
        await client.query('begin');
        open = true;
        await scalar(worksheetSql, [child, ids, {}, randomUUID()]);
        pending = peer.query(confirmSql, [child, 'questions', ids, request, before.preview_digest]).then(() => null, e => e);
        const deadline = Date.now() + 8000;
        while (!await scalar('select pg_backend_pid()=any(pg_blocking_pids($1))', [pid])) {
          assert.ok(Date.now() < deadline, 'confirmation must wait for the writer');
          await delay(10);
        }
        await client.query('commit');
        open = false;
        const error = await pending;
        assert.equal(error?.code, scopeChanged.code);
        assert.equal(error.message, scopeChanged.message);
      } finally {
        if (open) await client.query('rollback');
        if (pending) await pending;
        await peer.end();
      }
      assert.equal(await scalar('select count(*)::int from public.cleanup_jobs where id=$1', [request]), 0);
      assert.equal(await scalar("select count(*)::int from public.worksheet_jobs where child_id=$1 and status='queued'", [child]), 2);
      const fresh = await preview('questions');
      assert.equal(fresh.worksheets, 2);
      assert.notEqual(fresh.preview_digest, before.preview_digest);
      assert.equal(await confirm('questions', ids, request, fresh.preview_digest), request);
      const claim = await scalar('select public.claim_cleanup_job($1)', [request]);
      await client.query('reset role');
      await client.query("select set_config('request.jwt.claims',$1,false)", [JSON.stringify({role:'service_role'})]);
      await client.query('select public.finish_cleanup_job($1,$2,null)', [request, claim.lease_token]);
      await signIn();
      assert.equal(await scalar('select count(*)::int from public.wrong_questions where id=$1', ids), 0);
      assert.equal(await confirm('questions', ids, request, fresh.preview_digest), request);
      await assert.rejects(confirm('questions', ids, request, before.preview_digest), {code:'22023'});
      await assert.rejects(confirm('questions', [randomUUID()], request, fresh.preview_digest), {code:'22023'});
      await assert.rejects(confirm('originals', ids, request, fresh.preview_digest), {code:'22023'});
      await assert.rejects(confirm('questions', ids, randomUUID(), fresh.preview_digest), scopeChanged);
      await denied("select public.request_question_cleanup($1,'questions',$2,$3,'永久删除')", [child, ids, request]);
      await login(user, randomUUID());
      await denied(confirmSql, [child, 'questions', ids, request, fresh.preview_digest]);
      await signIn();
    });

    await check('a draft crossing 24 hours invalidates the old approval and a replay keeps the original draft set', async () => {
      const drafts = [randomUUID(), randomUUID(), randomUUID()];
      for (const id of drafts) await scalar('select public.begin_question_ocr($1,$2)', [child,id]);
      async function age(id) {
        await client.query('reset role');
        await client.query("update public.question_ocr_drafts set created_at=now()-interval '25 hours' where id=$1", [id]);
        await signIn();
      }
      await age(drafts[0]);
      const initial = await preview('abandoned_ocr', []);
      await age(drafts[1]);
      const key = randomUUID();
      await assert.rejects(confirm('abandoned_ocr', [], key, initial.preview_digest), scopeChanged);
      assert.equal(await scalar('select count(*)::int from public.question_ocr_drafts where id=any($1) and deleting', [drafts]), 0);
      const final = await preview('abandoned_ocr', []);
      assert.deepEqual([...final.draft_ids].sort(), drafts.slice(0,2).sort());
      assert.equal(await confirm('abandoned_ocr', [], key, final.preview_digest), key);
      await age(drafts[2]);
      assert.equal(await confirm('abandoned_ocr', [], key, final.preview_digest), key);
      assert.equal(await scalar('select deleting from public.question_ocr_drafts where id=$1', [drafts[2]]), false);
      assert.deepEqual((await scalar('select draft_ids from public.cleanup_jobs where id=$1', [key])).sort(), [...final.draft_ids].sort());
    });

    await check('manual original cleanup binds child-wide exports and AI results, excluding unrelated worksheets', async () => {
      const question = [await scalar('select public.save_review_question($1,$2)', [
        child, {kind:'question', subject:'math', prompt:'8 + 1', answers:['9']},
      ])];
      const original = await preview('originals', question);
      await scalar(worksheetSql, [child, question, {}, randomUUID()]);
      assert.equal((await preview('originals', question)).preview_digest, original.preview_digest);
      const key = randomUUID(), exported = randomUUID(), report = randomUUID();
      await client.query('reset role');
      await client.query('insert into public.child_export_jobs(id,child_id,family_id,owner_id,session_id,sections) values($1,$2,$3,$4,$5,$6)',
        [exported, child, family, user, session, '[]']);
      await client.query("insert into public.child_export_rows values($1,'questions',1,$2)", [exported, {fixture:true}]);
      await signIn();
      const afterExport = await preview('originals', question);
      assert.equal(afterExport.exports, 1);
      await assert.rejects(confirm('originals', question, key, original.preview_digest), scopeChanged);
      await client.query('reset role');
      await client.query(`insert into public.ai_analysis_requests
        (id,child_id,family_id,owner_id,input_hash,policy_version,state,expires_at,result)
        values($1,$2,$3,$4,'fixture',1,'completed',now()+interval '1 day',$5)`, [report,child,family,user,{fixture:true}]);
      await signIn();
      await assert.rejects(confirm('originals', question, key, afterExport.preview_digest), scopeChanged);
      const approved = await preview('originals', question);
      assert.equal(approved.worksheets, 0);
      assert.equal(approved.review_items, 0);
      assert.equal(approved.ai_requests, 1);
      assert.equal(await confirm('originals', question, key, approved.preview_digest), key);
      await client.query('reset role');
      assert.equal(await scalar('select state from public.child_export_jobs where id=$1', [exported]), 'revoked');
      assert.equal(await scalar('select count(*)::int from public.child_export_rows where export_id=$1', [exported]), 0);
      assert.equal(await scalar('select state from public.ai_analysis_requests where id=$1', [report]), 'discarded');
      await signIn();
      assert.equal(await scalar("select count(*)::int from public.worksheet_jobs where question_ids && $1 and status='queued'", [question]), 1);
      await denied("select public.request_question_cleanup_before_binding($1,'originals',$2,$3,'永久删除')", [child, question, randomUUID()]);
    });

    await check('new automatic review snapshots invalidate question deletion but leave original-only approval intact', async () => {
      const question = [await scalar('select public.save_review_question($1,$2)', [
        child, {kind:'question', subject:'math', prompt:'7 + 2', answers:['9']},
      ])];
      await client.query('reset role');
      await client.query("update public.wrong_questions set review_due_at=now()-interval '1 day' where id=$1", question);
      await signIn();
      const original = await preview('originals', question);
      const prior = await preview('questions', question);
      assert.equal(prior.unfinished_reviews, 0);
      assert.equal(prior.review_items, 0);
      assert.ok(await scalar('select public.generate_daily_wrong_review_task($1)', [child]));
      const ready = await preview('questions', question);
      assert.equal(ready.unfinished_reviews, 1);
      assert.equal(ready.review_items, 1);
      assert.equal((await preview('originals', question)).preview_digest, original.preview_digest);
      const key = randomUUID();
      await assert.rejects(confirm('questions', question, key, prior.preview_digest), scopeChanged);
      assert.equal(await scalar('select source_deleted from public.task_review_items where wrong_question_id=$1', question), false);
      assert.equal(await confirm('questions', question, key, ready.preview_digest), key);
    });

    await check('an adopted similar question needs a fresh approval before its source link is removed', async () => {
      const save = prompt => scalar('select public.save_review_question($1,$2)', [child,
        {kind:'question', subject:'math', prompt, answers:['9']}]);
      const source = await save('4 + 5'), derived = await save('3 + 6');
      const before = await preview('questions', [source]);
      assert.equal(before.linked_questions, 0);
      await client.query('reset role');
      await client.query(`insert into public.question_ai_origins
        (question_id,child_id,source_question_id,source_version,request_id,model_version,prompt_version,confidence,generated_hash,answer_check)
        values($1,$2,$3,1,$4,'fixture','v1',1,'fixture','{}')`, [derived,child,source,randomUUID()]);
      await signIn();
      const request = randomUUID();
      await assert.rejects(confirm('questions', [source], request, before.preview_digest), scopeChanged);
      const fresh = await preview('questions', [source]);
      assert.equal(fresh.linked_questions, 1);
      assert.equal(await confirm('questions', [source], request, fresh.preview_digest), request);
      const claim = await scalar('select public.claim_cleanup_job($1)', [request]);
      await client.query('reset role');
      await client.query("select set_config('request.jwt.claims',$1,false)", [JSON.stringify({role:'service_role'})]);
      await client.query('select public.finish_cleanup_job($1,$2,null)', [request,claim.lease_token]);
      assert.equal(await scalar('select source_question_id from public.question_ai_origins where question_id=$1', [derived]), null);
      assert.equal(await scalar('select count(*)::int from public.wrong_questions where id=$1', [derived]), 1);
    });
  } finally { await login(); }
}
