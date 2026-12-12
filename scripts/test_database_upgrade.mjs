// Upgrade a populated historical database through the actual migration files.
// Auth/Storage are schema fixtures; this is not a hosted Supabase rehearsal.
import assert from 'node:assert/strict';
import {randomUUID, createHash} from 'node:crypto';
import {mkdir, readFile, writeFile} from 'node:fs/promises';
import {startTestDatabase} from './fixtures/database.mjs';
import {RENDERER_VERSION} from '../supabase/functions/_shared/worksheet_pdf.mjs';
import {freePort} from './fixtures/http_test_tools.mjs';
import {daytimeReviewZone, generateDuringReviewChange} from './fixtures/review_generation.mjs';
import {seedLegacyScheduleWindows, verifyLegacyScheduleWindows} from './test_schedule_time_window_cases.mjs';
import {seedSettledPlanTimer,verifySettledPlanPause} from './fixtures/settled_plan_pause.mjs';

const output = 'build/database_upgrade', runId = randomUUID();
await mkdir(output, {recursive: true});
const report = {runId, passed: false, status: 'running', scope: 'Populated local PostgreSQL upgrade; Auth/Storage schema fixtures',
  checkpoints: [], checks: [], migrations: []};
const saveReport = () => writeFile(`${output}/results.json`, JSON.stringify(report, null, 2) + '\n');
await saveReport();
const owner = randomUUID(), outsider = randomUUID(), session = randomUUID();
const raceOwner = randomUUID(), pendingOwner = randomUUID(), snoozeOwner = randomUUID();
const data = {}, saved = [];
let database, client;
const scalar = async (sql, args = []) => Object.values((await client.query(sql, args)).rows[0])[0];
async function login(user = owner, currentSession = session) {
  await client.query('reset role');
  await scalar("select set_config('request.jwt.claims',$1,false)", [JSON.stringify({sub: user, role: 'authenticated',
    session_id: currentSession, email: user === owner ? 'upgrade@example.test' : 'outsider@example.test',
    iat: Math.floor(Date.now() / 1000)})]);
  await client.query('set role authenticated');
}
async function clearIdentity() {
  await client.query('reset role');
  await scalar("select set_config('request.jwt.claims','{}',false)");
}
async function authorize() {
  await login();
  const result = await client.query("select * from public.verify_parent_pin($1,'2468')", [data.family]);
  assert.equal(result.rows[0].verified, true);
}
async function check(name, action) {
  await action(); report.checks.push(name); console.log('PASS ' + name);
}
async function capture(table, condition, parameters) {
  assert.match(table, /^[a-z_]+$/);
  await clearIdentity();
  const rows = (await client.query(`select to_jsonb(t) as row from public.${table} t where ${condition}`, parameters)).rows.map(row => row.row);
  assert.ok(rows.length > 0, `No historical ${table} rows captured`);
  saved.push({table, condition, parameters, rows});
  await login();
}
async function wallet(child) {
  return scalar('select jsonb_build_object(\'coins\',coin_balance,\'frozen\',frozen_balance,\'xp\',xp) from public.wallets where child_id=$1', [child]);
}
async function task(child, title) {
  const day = await scalar('select public.family_today($1)', [child]);
  const template = await scalar('select public.save_task_schedule($1,$2)', [child, {title, recurrence: 'once',
    starts_on: day, ends_on: day, start_time: '00:00', due_time: '23:59', coins: 25, xp: 20, minimum_seconds: 0}]);
  return scalar('select id from public.task_instances where template_id=$1', [template]);
}
async function seedCore() {
  await login();
  data.family = await scalar("select public.onboard_family('Upgrade',$1,'Historical child',2::smallint)", [await daytimeReviewZone(scalar)]);
  data.child = await scalar('select id from public.children where family_id=$1', [data.family]);
  await scalar("select public.set_parent_pin($1,'2468')", [data.family]); await authorize();
  data.reviewChild = await scalar("select public.create_child($1,'Review child',2::smallint)", [data.family]);
  data.completed = await task(data.child, 'Historical completed task');
  data.pending = await task(data.child, 'Historical queued task');
  data.completionKey = `upgrade:${randomUUID()}`;
  await scalar('select public.start_task($1)', [data.completed]);
  await scalar('select public.complete_task($1,$2)', [data.completed, data.completionKey]);
  assert.deepEqual(await wallet(data.child), {coins: 25, frozen: 0, xp: 20});
  await capture('families', 'id=$1', [data.family]);
  await capture('children', 'family_id=$1', [data.family]);
  await capture('task_instances', 'child_id=$1', [data.child]);
  await capture('ledger_entries', 'source_id=$1', [data.completed]);
}
async function seedReview() {
  await authorize();
  data.math = await scalar('select public.save_review_question($1,$2)', [data.reviewChild,
    {kind: 'question', subject: 'math', prompt: '2 + 2 = ?', answers: ['4'], explanation: '相加'}]);
  data.pinyin = await scalar('select public.save_review_question($1,$2)', [data.reviewChild,
    {kind: 'pinyin', subject: 'chinese', prompt: '重庆', answers: ['chóng qìng'], context: '重庆是一座城市。', pronunciation_confirmed: true}]);
  data.review = await scalar('select public.generate_daily_wrong_review_task($1)', [data.reviewChild]);
  await scalar('select public.start_task($1)', [data.review]);
  data.answerCommand = randomUUID();
  await scalar('select public.submit_review_answer($1,$2,$3,$4)', [data.review, data.math, '4', data.answerCommand]);
  assert.equal(await scalar("select count(*)::int from public.task_review_items where task_instance_id=$1 and result=true", [data.review]), 1);
  await capture('wrong_questions', 'child_id=$1', [data.reviewChild]);
  await capture('wrong_question_answers', 'question_id=any($1::uuid[])', [[data.math, data.pinyin]]);
  await capture('task_review_items', 'task_instance_id=$1', [data.review]);
  await capture('task_review_answer_keys', 'task_id=$1', [data.review]);
}
async function seedEconomy() {
  await authorize(); data.adjustment = randomUUID();
  await scalar('select public.adjust_wallet($1,200,0,$2,$3)', [data.child, 'Historical adjustment', data.adjustment]);
  data.reward = await scalar('select public.save_reward($1,$2)', [data.family, {title: 'Family reading', cost: 100, rules: '周末一起阅读'}]);
  data.redemptionCommand = randomUUID();
  const version = await scalar('select version from public.rewards where id=$1', [data.reward]);
  data.redemption = await scalar('select public.request_reward($1,$2,$3,$4)', [data.child, data.reward, data.redemptionCommand, version]);
  await scalar("select public.transition_redemption($1,'approve','Historical approval')", [data.redemption]);
  assert.deepEqual(await wallet(data.child), {coins: 125, frozen: 100, xp: 20});
  await capture('rewards', 'id=$1', [data.reward]);
  await capture('redemptions', 'id=$1', [data.redemption]);
  await capture('wallets', 'child_id=any($1::uuid[])', [[data.child, data.reviewChild]]);
  await capture('ledger_entries', 'child_id=$1', [data.child]);
}
async function seedWorksheet() {
  await authorize(); data.worksheet = randomUUID();
  await scalar('select public.request_worksheet($1,$2,$3,$4)', [data.reviewChild, [data.pinyin, data.math],
    {title: 'Historical worksheet', include_questions: true, include_answers: false, include_explanations: true}, data.worksheet]);
  assert.equal(await scalar('select renderer_version from public.worksheet_jobs where id=$1', [data.worksheet]), 'a4-v1');
  await capture('worksheet_jobs', 'id=$1', [data.worksheet]);
  await capture('worksheet_items', 'worksheet_id=$1', [data.worksheet]);
  await capture('audit_logs', 'family_id=$1', [data.family]);
}
async function seedOffline() {
  await authorize();
  const snapshot = await scalar('select public.task_sync_snapshot($1)', [data.child]);
  const pending = snapshot.tasks.find(row => row.id === data.pending);
  data.start = {command_id: randomUUID(), task_id: pending.id, kind: 'start', lease_id: snapshot.lease_id,
    expected_version: pending.sync_version, predecessor_id: null, occurred_at: await scalar('select clock_timestamp()::text')};
  data.finish = {...data.start, command_id: randomUUID(), kind: 'complete', predecessor_id: data.start.command_id,
    occurred_at: await scalar('select clock_timestamp()::text')};
  await capture('task_sync_leases', 'id=$1', [snapshot.lease_id]);
  assert.equal(pending.status, 'ready');
}
async function seedEmptyReview() {
  await login(raceOwner);
  const family = await scalar("select public.onboard_family('Archive overlap',$1,'Race child',2::smallint)", [await daytimeReviewZone(scalar)]);
  const child = data.raceChild = await scalar('select id from public.children where family_id=$1', [family]);
  await scalar("select public.set_parent_pin($1,'2468')", [family]);
  await scalar("select public.verify_parent_pin($1,'2468')", [family]);
  const saveQuestion = prompt => scalar('select public.save_review_question($1,$2)', [child,
    {kind: 'question', subject: 'math', prompt, answers: ['4']}]);
  const archived = await saveQuestion('3 + 1');
  data.emptyReview = await generateDuringReviewChange(client, child, () =>
    client.query('select public.archive_review_questions($1,$2,true)', [child, [archived]]));
  assert.ok(data.emptyReview, 'Historical generator must produce the orphan on a real lock conflict');
  assert.equal((await scalar('select public.load_review_task($1)', [data.emptyReview])).items.length, 0);
  data.lateQuestion = await saveQuestion('2 + 2');
  assert.equal(await scalar('select public.generate_daily_wrong_review_task($1)', [child]), data.emptyReview);

  await clearIdentity();
  // Preserve copies of the same empty shape carrying independent kinds of
  // history. The source itself is the untouched, reproducible old generator row.
  const protectedRows = [];
  async function copyEmptyReview() {
    const id = randomUUID(), daysAgo = protectedRows.push(id);
    await client.query(`insert into public.task_instances
      select (jsonb_populate_record(null::public.task_instances,to_jsonb(t)||jsonb_build_object(
        'id',$2::uuid,'due_date',t.due_date-$3::int,
        'idempotency_key','auto-review:'||t.child_id||':'||(t.due_date-$3::int)))).*
      from public.task_instances t where t.id=$1`, [data.emptyReview, id, daysAgo]);
    return id;
  }
  const started = await copyEmptyReview(), receipt = await copyEmptyReview(), ledger = await copyEmptyReview();
  const erased = await copyEmptyReview(), audited = await copyEmptyReview(), withItem = await copyEmptyReview();
  await client.query("update public.task_instances set status='in_progress',started_at=now() where id=$1", [started]);
  await client.query("insert into public.task_command_receipts(user_id,command_id,task_id,request,outcome,result_version) values($1,$2,$3,'{}','applied',1)",
    [raceOwner, randomUUID(), receipt]);
  await client.query("insert into public.ledger_entries(child_id,asset_type,amount,source_type,source_id,idempotency_key) values($1,'coin',1,'task',$2,$3)",
    [child, ledger, randomUUID()]);
  await client.query("update public.task_instances set expected_minutes=2,status='skipped' where id=$1", [erased]);
  await client.query("insert into public.audit_logs(family_id,actor_user_id,action,target_type,target_id) values($1,$2,'task.note_saved','task',$3)",
    [family, raceOwner, audited]);
  await client.query(`insert into public.task_review_items(task_instance_id,wrong_question_id,sequence,prompt,subject,review_kind,question_version)
    select $1,id,1,final_text,subject,review_kind,content_version from public.wrong_questions where id=$2`, [withItem, data.lateQuestion]);
  await capture('task_instances', 'id=any($1::uuid[])', [protectedRows]);
  await capture('task_review_items', 'task_instance_id=$1', [withItem]);
  await capture('task_command_receipts', 'task_id=$1', [receipt]);
  await capture('ledger_entries', 'source_id=$1', [ledger]);
  await capture('audit_logs', 'target_id=$1', [audited]);
}
async function seedLegacyPushDevice() {
  await clearIdentity();
  // A formerly valid transport may still have a live token and an outstanding
  // delivery lease. Allow a retired fixture value in the pre-upgrade schema.
  await client.query("alter table public.parent_push_devices drop constraint parent_push_devices_transport_check, add constraint parent_push_devices_transport_check check (transport in ('retired','apns','gateway'))");
  const token = 'b'.repeat(64);
  for (const transport of ['retired', 'apns', 'gateway']) {
    const device = randomUUID();
    data[transport] = device;
    await client.query(`insert into public.parent_push_devices
      (device_id, family_id, owner_id, secret_hash, intent_version, scope_nonce, state, transport, registration_token, registration_hash, expires_at)
      values ($1, $2, $3, 'test', 3, $4, 'enabled', $5, $6, $7, now()+interval '1 day')`,
      [device, data.family, owner, randomUUID(), transport, token, createHash('sha256').update(token).digest('hex')]);
    if (transport !== 'retired') await capture('parent_push_devices', 'device_id=$1', [device]);
    await clearIdentity();
  }
  await client.query(`insert into public.parent_notification_settings (family_id,user_id,enabled,weekly_reports,quiet_start,quiet_end)
    values ($1,$2,true,true,'00:00','00:00') on conflict (family_id,user_id) do update
    set enabled=true,weekly_reports=true,quiet_start='00:00',quiet_end='00:00'`,[data.family,owner]);
  data.pushLease = randomUUID();
  data.pushJob = await scalar(`insert into public.parent_push_jobs
    (family_id,owner_id,child_id,notification_key,kind,state,attempts,expires_at,device_id,device_version,device_token_hash,lease_token,lease_until)
    values ($1,$2,$3,'upgrade:push','weekly','running',1,now()+interval '1 day',$4,3,'old hash',$5,now()+interval '2 minutes') returning id`,
    [data.family, owner, data.child, data.retired, data.pushLease]);
}
async function seedPendingReviewStart() {
  await login(raceOwner);
  const family = await scalar('select family_id from public.children where id=$1',[data.raceChild]);
  await scalar("select public.verify_parent_pin($1,'2468')",[family]);
  data.pendingReviewChild = await scalar("select public.create_child($1,'Pending review at upgrade',1::smallint)",[family]);
  const prompt = {kind:'question',subject:'math',prompt:'2 + 2',answers:['4']};
  data.editedQuestion = await scalar('select public.save_review_question($1,$2)',[data.pendingReviewChild,prompt]);
  const cache = await scalar('select public.task_sync_snapshot($1)',[data.pendingReviewChild]);
  const task = cache.tasks[0];
  data.cachedReviewStart = {kind:'review_start', task_id:task.id, command_id:randomUUID(), lease_id:cache.lease_id,
    expected_version:task.sync_version, occurred_at:await scalar('select clock_timestamp()::text')};
  await scalar('select public.save_review_question($1,$2,$3)',
    [data.pendingReviewChild,{...prompt,prompt:'2 + 3',answers:['5']},data.editedQuestion]);
  assert.equal((await scalar('select public.load_review_task($1)',[task.id])).items[0].prompt,'2 + 2');
}
const historicalWorksheets = [];
async function seedWorksheets(rendererVersion) {
  await login(raceOwner);
  const family = await scalar('select family_id from public.children where id=$1', [data.pendingReviewChild]);
  await scalar("select public.verify_parent_pin($1,'2468')", [family]);
  for (const status of ['queued', 'running', 'ready']) {
    const id = randomUUID();
    await scalar('select public.request_worksheet($1,$2,$3,$4)', [data.pendingReviewChild, [data.editedQuestion],
      {title: rendererVersion + ' ' + status}, id]);
    if (status !== 'queued') {
      const claim = await scalar('select public.claim_worksheet($1)', [id]);
      if (status === 'ready') {
        await clearIdentity();
        await client.query("insert into storage.objects(bucket_id,name) values('worksheets',$1)", [claim.pdf_path]);
        await scalar("select set_config('request.jwt.claims',$1,false)", [JSON.stringify({role: 'service_role'})]);
        await client.query('set role service_role');
        await scalar('select public.finish_worksheet($1,$2,$3)', [id, claim.lease_token,
          {pages: 1, byte_size: 6000000, sha256: 'b'.repeat(64), renderer_version: rendererVersion}]);
        await login(raceOwner);
      }
    }
    const row = await scalar('select to_jsonb(j) from public.worksheet_jobs j where id=$1', [id]);
    assert.equal(row.renderer_version, rendererVersion);
    assert.equal(row.status, status);
    historicalWorksheets.push(row);
  }
}

async function seedPendingQuestion() {
  await login(pendingOwner);
  data.pendingFamily = await scalar("select public.onboard_family('Pending review upgrade','UTC','Older child',2::smallint)");
  data.pendingChild = await scalar('select id from public.children where family_id=$1', [data.pendingFamily]);
  await scalar("select public.set_parent_pin($1,'2468')", [data.pendingFamily]);
  await scalar("select public.verify_parent_pin($1,'2468')", [data.pendingFamily]);
  data.pendingQuestionDraft = randomUUID();
  const draft = await scalar('select public.begin_child_question_upload($1,$2,$3)',
    [data.pendingChild, data.pendingQuestionDraft, 'e'.repeat(64)]);
  await client.query("insert into storage.objects(bucket_id,name) values ('wrong-question-images',$1),('wrong-question-images',$2)",
    [draft.original_path, draft.processed_path]);
  const config = {kind:'question', subject:'math', prompt:'Historical pending question', answers:[],
    ocr_confirmed:true, requires_parent_review:true};
  assert.equal((await scalar('select public.submit_child_question($1,$2,$3)',
    [draft.id, config, null])).state, 'pending');
  const overview = await scalar('select public.family_overview($1)', [data.pendingFamily]);
  assert.ok(!Object.hasOwn(overview.children.find(c => c.child_id === data.pendingChild), 'pending_question_reviews'));
  await capture('question_ocr_drafts', 'id=$1', [draft.id]);
}

const aiInput = {text:'2 + 3 = ?', subject:'math'};
const legacyClaim = 'select public.claim_ai_analysis($1,$2,$3,$4,$5,$6)';
const availableClaim = 'select public.claim_ai_analysis($1,$2,$3,$4,$5,$6,$7)';
const aiArgs = id => [pendingOwner, session, data.pendingChild, id, aiInput, 0];
async function asServiceRole() {
  await clearIdentity();
  await scalar(`select set_config('request.jwt.claims','{"role":"service_role"}',false)`);
  await client.query('set role service_role');
}
async function seedOpenAiClaim() {
  await clearIdentity();
  await assert.rejects(client.query("update public.ai_gateway_config set provider='deepseek'"), {code:'23514'});
  await client.query("update public.ai_gateway_config set enabled=true, model='historical-model', reserve_cents=37");
  data.aiConfig = await scalar('select to_jsonb(c) from public.ai_gateway_config c');
  await login(pendingOwner);
  await scalar("select public.verify_parent_pin($1,'2468')", [data.pendingFamily]);
  await scalar('select public.update_ai_settings($1,0,$2)', [data.pendingFamily,
    {enabled:true, monthly_limit:2, budget_cents:100, retention_days:7}]);
  await asServiceRole();
  data.oldClaim = await scalar(legacyClaim, aiArgs(randomUUID()));
  assert.deepEqual([data.oldClaim.status, data.oldClaim.provider, data.oldClaim.model],
    ['claimed', 'openai', 'historical-model']);
}

const checkpoints = new Map([
  ['202612030113_report_retest_attempts.sql', ['113: a running final-day task rejects its valid recorded pause after settlement', async () => {
    data.settledTimer=await seedSettledPlanTimer({client,scalar,login});
    const old=await scalar('select public.apply_task_command($1)',[data.settledTimer.pause]);
    assert.equal(old.outcome,'conflict');
    assert.equal(old.reason,'长期计划已经结算，请联系家长处理');
    assert.equal(old.task.status,'in_progress');
    assert.ok(old.task.active_started_at);
  }]],
  ['202612030112_expired_family_invitation.sql', ['112: old accuracy includes two first corrections and a separate legacy answer without a stage', async () => {
    const {user,family,child,task} = data.reviewStatement;
    await login(user);
    await scalar("select public.verify_parent_pin($1,'2468')",[family]);
    const old = await scalar("select public.learning_report($1,'week')",[child]);
    assert.deepEqual(old.reviews,{answered:2,correct:2,accuracy:1});
    assert.deepEqual((await client.query('select review_step_snapshot from public.task_review_items where task_instance_id=$1',[task])).rows,
      [{review_step_snapshot:0},{review_step_snapshot:0}]);
    await capture('task_review_items','task_instance_id=$1',[task]);
    await capture('ledger_entries','source_id=$1',[task]);
    await authorize();
    const legacy = await scalar("select public.learning_report($1,'week')",[data.reviewChild]);
    assert.deepEqual(legacy.reviews,{answered:1,correct:1,accuracy:1});
  }]],
  ['202612020110_idempotent_schedule_creation.sql', ['110: old generation produces inverted New York windows for daily tasks and long plans', async () => {
    data.legacyWindows = await seedLegacyScheduleWindows({client,scalar,login});
  }]],
  ['202612020108_child_practice_worksheets.sql', ['108: an authorized child PDF cleanup rolls back at the old worksheet constraint after file verification', async () => {
    const {user, family, child} = data.reviewStatement;
    await login(user);
    await scalar("select public.verify_parent_pin($1,'2468')", [family]);
    const question = await scalar('select public.save_review_question($1,$2)', [child,
      {kind:'question', subject:'math', prompt:'Historical child PDF', answers:['4']}]);
    await scalar('select public.revoke_parent_authorization($1)', [family]);
    const id = randomUUID(), cleanup = randomUUID();
    assert.equal(await scalar('select public.request_child_worksheet($1,$2,$3)', [child,[question],id]), id);
    await asServiceRole();
    const render = await scalar('select public.claim_child_worksheet_job($1,$2,$3)', [child,id,user]);
    assert.equal(render.status, 'claimed');
    await clearIdentity();
    await client.query("insert into storage.objects(bucket_id,name) values('worksheets',$1)", [render.pdf_path]);
    await asServiceRole();
    const version = await scalar('select renderer_version from public.worksheet_jobs where id=$1',[id]);
    await scalar('select public.finish_worksheet($1,$2,$3)', [id,render.lease_token,
      {pages:1, byte_size:4096, sha256:'c'.repeat(64), renderer_version:version}]);
    await login(user);
    assert.equal((await scalar('select public.read_child_worksheet($1,$2)', [child,id])).status, 'ready');
    await scalar("select public.verify_parent_pin($1,'2468')", [family]);
    assert.equal(await scalar("select public.request_worksheet_cleanup($1,$2,'永久删除')", [id,cleanup]), cleanup);
    await asServiceRole();
    const lease = await scalar('select public.claim_cleanup_job($1,8)', [cleanup]);
    assert.equal(lease.status, 'claimed');
    assert.deepEqual(lease.manifest, [{bucket:'worksheets',path:render.pdf_path}]);
    await clearIdentity();
    const removed = await client.query("delete from storage.objects where bucket_id='worksheets' and name=$1", [render.pdf_path]);
    assert.equal(removed.rowCount, 1);
    await asServiceRole();
    const progress = await scalar("select public.confirm_cleanup_batch('cleanup',$1,$2,0,$3)", [cleanup,lease.lease_token,JSON.stringify(lease.manifest)]);
    assert.equal(progress.file_offset, 1);
    await assert.rejects(client.query('select public.finish_cleanup_job($1,$2)', [cleanup,lease.lease_token]),
      {code:'23514',constraint:'worksheet_child_config'});
    const state = (await client.query('select status,lease_token,verified_files from public.cleanup_jobs where id=$1', [cleanup])).rows[0];
    assert.deepEqual(state, {status:'running',lease_token:lease.lease_token,verified_files:1});
    assert.deepEqual((await client.query('select status,question_ids,pdf_path from public.worksheet_jobs where id=$1',[id])).rows,
      [{status:'deleting',question_ids:[question],pdf_path:render.pdf_path}]);
    assert.equal(await scalar('select count(*)::int from public.worksheet_items where worksheet_id=$1',[id]), 1);
    assert.equal(await scalar("select count(*)::int from public.audit_logs where action='cleanup.completed' and target_id=$1",[cleanup]), 0);
    data.childPdfCleanup = {user, child, question, id, cleanup, token:lease.lease_token, path:render.pdf_path};
  }]],
  ['202612020103_review_reward_statement.sql', ['103: a parent preview and an accepted cleanup job predate confirmation binding', async () => {
    const {user, family, child} = data.reviewStatement;
    await login(user);
    await scalar("select public.verify_parent_pin($1,'2468')", [family]);
    async function addQuestion(prompt) {
      return scalar('select public.save_review_question($1,$2)', [child, {kind:'question', subject:'math', prompt, answers:['4']}]);
    }
    const queuedQuestion = await addQuestion('Pending at upgrade');
    const queuedJob = randomUUID();
    await scalar("select public.request_question_cleanup($1,'questions',$2,$3,'永久删除')", [child,[queuedQuestion],queuedJob]);
    const selected = await addQuestion('Previewed before upgrade');
    const preview = await scalar("select public.preview_question_cleanup($1,'questions',$2)", [child,[selected]]);
    assert.deepEqual(preview.question_ids,[selected]);
    assert.ok(!Object.hasOwn(preview,'preview_digest'));
    data.cleanupConfirmation = {user,family,child,queuedJob,queuedQuestion,selected};
  }]],
  ['202612020102_redemption_ledger_details.sql', ['102: completed review with earned and capped coins predates wallet statements', async () => {
    await clearIdentity();
    const user = randomUUID();
    await client.query('insert into auth.users values($1,$2)', [user, 'review-statement-upgrade@example.test']);
    await login(user);
    const family = await scalar("select public.onboard_family('Review income',$1,'Child',2::smallint)", [await daytimeReviewZone(scalar)]);
    const child = await scalar('select id from public.children where family_id=$1', [family]);
    await scalar("select public.set_parent_pin($1,'2468')", [family]);
    await scalar("select public.verify_parent_pin($1,'2468')", [family]);
    await scalar('select public.set_daily_coin_limit($1,10)', [child]);
    const questions = [];
    for (const prompt of ['2 + 2', '1 + 3']) {
      questions.push(await scalar('select public.save_review_question($1,$2)', [child,
        {kind:'question', subject:'math', prompt, answers:['4'], ocr_confirmed:true}]));
    }
    const task = await scalar('select public.generate_daily_wrong_review_task($1)', [child]);
    await scalar('select public.start_task($1)', [task]);
    for (const question of questions) {
      await scalar("select public.submit_review_answer($1,$2,'4',$3,2::smallint)", [task, question, randomUUID()]);
    }
    const page = await scalar("select public.economy_page($1,$2,'ledger')", [child, family]);
    const entry = page.items.find(row => row.source_id === task && row.asset_type === 'coin');
    assert.ok(entry && !Object.hasOwn(entry,'review_task_id'));
    assert.deepEqual(await wallet(child), {coins:10, frozen:0, xp:30});
    const review = await scalar('select public.load_review_task($1)', [task]);
    data.reviewStatement = {user, family, child, task, entry, prompts:review.items.map(item => item.prompt_snapshot ?? item.prompt)};
  }]],
  ['202612020101_worksheet_long_explanations.sql', ['101: historical redemption freeze has a stable ledger ID and no display title', async () => {
    await authorize();
    const page = await scalar("select public.economy_page($1,$2,'ledger')", [data.child, data.family]);
    const freeze = page.items.find(row => row.source_type === 'redemption_freeze' && row.source_id === data.redemption);
    assert.ok(freeze);
    assert.ok(!Object.hasOwn(freeze, 'reward_title'));
    data.legacyFreeze = freeze;
  }]],
  ['202612020098_original_image_retention.sql', ['098: an offline pinyin review starts but its final answer returns a conflict', async () => {
    const user = randomUUID();
    await clearIdentity();
    await client.query('insert into auth.users values($1,$2)', [user, 'pinyin-upgrade@example.test']);
    await login(user);
    const family = await scalar("select public.onboard_family('Pinyin upgrade',$1,'Child',2::smallint)", [await daytimeReviewZone(scalar)]);
    const child = await scalar('select id from public.children where family_id=$1', [family]);
    await scalar("select public.set_parent_pin($1,'2468')", [family]);
    await scalar("select public.verify_parent_pin($1,'2468')", [family]);
    const question = await scalar('select public.save_review_question($1,$2)', [child,
      {kind:'pinyin', subject:'chinese', prompt:'银行', context:'妈妈去了银行。', answers:['yín háng'], pronunciation_confirmed:true}]);
    const snapshot = await scalar('select public.task_sync_snapshot($1)', [child]);
    const task = snapshot.tasks.find(row => row.source_type === 'automatic_wrong_review');
    const start = {command_id:randomUUID(), kind:'review_start', task_id:task.id, lease_id:snapshot.lease_id,
      expected_version:task.sync_version, occurred_at:await scalar('select clock_timestamp()::text')};
    const begun = await scalar('select public.apply_task_command($1)', [start]);
    assert.equal(begun.outcome, 'applied');
    const review = await scalar('select public.load_review_task($1)', [task.id]);
    const answer = {...start, command_id:randomUUID(), kind:'review_answer', predecessor_id:start.command_id,
      question_id:question, question_version:review.items[0].question_version, answer:'不知道', answer_confidence:1,
      occurred_at:await scalar('select clock_timestamp()::text')};
    const receipt = await scalar('select public.apply_task_command($1)', [answer]);
    assert.equal(receipt.outcome, 'conflict');
    assert.equal((await scalar('select public.load_review_task($1)', [task.id])).items[0].result, null);
    data.pinyinOutbox = {user, child, answer};
  }]],
  ['202612020100_reward_maintenance_isolation.sql', ['100: queued worksheet, live v4 lease and published v4 PDF', () => seedWorksheets('a4-v4')]],
  ['202612020097_untimed_task_completion.sql', ['097: saved original and processed image before storage policy support', async () => {
    await clearIdentity();
    const id = randomUUID(), question = randomUUID(), folder = data.pendingFamily+'/'+id;
    data.legacyPhoto = {id, original:folder+'/original.jpg', processed:folder+'/processed.jpg'};
    await client.query("insert into public.wrong_questions(id,child_id,subject,final_text) values($1,$2,'math','Legacy photo stem')",
      [question,data.pendingChild]);
    await client.query(`insert into public.question_ocr_drafts(id,owner_id,child_id,status,question_id,original_path,processed_path,created_at)
      values($1,$2,$3,'saved',$4,$5,$6,now()-interval '2 years')`,
      [id,pendingOwner,data.pendingChild,question,data.legacyPhoto.original,data.legacyPhoto.processed]);
    await client.query("insert into storage.objects(bucket_id,name) values('wrong-question-images',$1),('wrong-question-images',$2)",
      [data.legacyPhoto.original,data.legacyPhoto.processed]);
    await capture('question_ocr_drafts','id=$1',[id]);
  }]],
  ['202612020096_report_knowledge_mastery.sql', ['096: untimed task still requires a start before check-off upgrade', async () => {
    const user = randomUUID();
    await clearIdentity();
    await client.query('insert into auth.users values($1,$2)', [user,'untimed@example.test']);
    await login(user);
    const family = await scalar("select public.onboard_family('Check-off trial','UTC','Child',2::smallint)");
    const child = await scalar('select id from public.children where family_id=$1', [family]);
    await scalar("select public.set_parent_pin($1,'2468')", [family]);
    await scalar("select public.verify_parent_pin($1,'2468')", [family]);
    const id = await task(child, 'Historical untimed task');
    const snapshot = await scalar('select public.task_sync_snapshot($1)', [child]);
    const command = {task_id:id, command_id:randomUUID(), kind:'complete', lease_id:snapshot.lease_id,
      occurred_at:snapshot.server_at, expected_version:snapshot.tasks.find(t=>t.id===id).sync_version};
    await assert.rejects(client.query('select public.complete_task($1,$2)', [id, randomUUID()]));
    assert.equal((await scalar('select public.apply_task_command($1)', [command])).outcome, 'conflict');
    assert.deepEqual(await wallet(child), {coins:0, frozen:0, xp:0});
    data.untimed = {user,child,id,command};
  }]],
  ['202609160008_task_maintenance.sql', ['008: old family, children, completed/pending tasks and ledger', seedCore]],
  ['202609160011_wrong_question_pinyin_review.sql', ['011: partially answered frozen review with private answer keys', seedReview]],
  ['202609170013_wallet_redemptions.sql', ['013: approved redemption, frozen balance and adjustment audit', seedEconomy]],
  ['202609170017_worksheet_dispatch.sql', ['017: queued v1 worksheet with frozen mixed question order', seedWorksheet]],
  ['202611040030_durable_image_uploads.sql', ['030: pre-upgrade offline lease and unsent command IDs', seedOffline]],
  ['202611230072_cleanup_file_progress.sql', ['072: real empty daily review and protected snapshots with business history', seedEmptyReview]],
  ['202611240073_review_candidate_lock.sql', ['073: active parent devices and a leased delivery on a retired transport', seedLegacyPushDevice]],
  ['202611260074_parent_push_transports.sql', ['074: published unstarted review, pre-upgrade offline start and later key edit', seedPendingReviewStart]],
  ['202611270075_refresh_unstarted_review.sql', ['075: queued worksheet, live v2 lease and published v2 PDF', () => seedWorksheets('a4-v2')]],
  ['202612010090_ai_classification_subject.sql', ['090: queued worksheet, live v3 lease and published v3 PDF', () => seedWorksheets('a4-v3')]],
  ['202611270077_review_backlog_before_generation.sql', ['077: a submitted child question predates the parent overview count', seedPendingQuestion]],
  ['202611270079_parent_apns_token_length.sql', ['079: a configured OpenAI gateway and an in-flight family request', seedOpenAiClaim]],
  ['202612010080_ai_gateway_providers.sql', ['080: a listed reward with the formerly accepted zero-length window', async () => {
    await login(pendingOwner);
    await scalar("select public.verify_parent_pin($1,'2468')", [data.pendingFamily]);
    data.zeroWindow = {title:'Historical reward', cost:80, available_from:'2028-02-29T09:00Z', available_until:'2028-02-29T17:00+08:00'};
    data.zeroReward = await scalar('select public.save_reward($1,$2)', [data.pendingFamily, data.zeroWindow]);
  }]],
  ['202612010086_reward_request_time.sql', ['086: an existing snooze for the daily review', async () => {
    await login(snoozeOwner);
    data.snoozeFamily = await scalar("select public.onboard_family('Reminder upgrade',$1,'Review child',2::smallint)", [await daytimeReviewZone(scalar)]);
    const child = await scalar('select id from public.children where family_id=$1', [data.snoozeFamily]);
    await scalar("select public.set_parent_pin($1,'2468')", [data.snoozeFamily]);
    await scalar("select public.verify_parent_pin($1,'2468')", [data.snoozeFamily]);
    await scalar('select public.save_review_question($1,$2)', [child, {kind:'question', subject:'math', prompt:'8 + 2', answers:['10'], ocr_confirmed:true}]);
    data.snoozeTask = (await scalar('select public.review_overview($1)', [child])).task_id;
    data.snoozeKey = randomUUID();
    data.snooze = await scalar('select public.set_review_reminder($1,30,$2,0)', [data.snoozeTask, data.snoozeKey]);
    assert.equal(data.snooze.revision, 1);
    assert.ok(data.snooze.remind_at);
    await capture('review_reminder_requests', 'task_id=$1', [data.snoozeTask]);
    await capture('audit_logs', "action='review_reminder_changed' and target_id=$1", [data.snoozeTask]);
  }]],
  ['202612010087_review_reminder_acceptance_time.sql', ['087: a task push authorized before the queue upgrade', async () => {
    const device=randomUUID(), nonce=randomUUID(), secret=randomUUID()+randomUUID(), registration='ab'.repeat(32);
    await login(snoozeOwner);
    const child=await scalar('select id from public.children where family_id=$1',[data.snoozeFamily]);
    const day=await scalar('select public.family_today($1)',[child]);
    await scalar('select public.prepare_task_push_device($1,$2,$3,1,$4)',[child,device,secret,nonce]);
    await scalar('select public.activate_task_push_device($1,$2,1,$3)',[device,secret,registration]);
    await clearIdentity();
    await client.query(`insert into public.task_instances(child_id,title,due_date,source_type,idempotency_key,scheduled_at)
      values($1,'Historical reminder',$3,'parent_template',$2,now()-interval '6 minutes')`,[child,randomUUID(),day]);
    await client.query('set role service_role');
    assert.equal(await scalar('select public.enqueue_task_push_jobs()'),1);
    const [lease]=await scalar('select public.claim_task_push_jobs(1)');
    const message=await scalar('select public.authorize_task_push_job($1,$2)',[lease.job_id,lease.lease_token]);
    assert.equal(message.status,'authorized');
    data.taskPush087={lease,message,child};
  }]],
]);

try {
  database = await startTestDatabase({port: await freePort(),
    users: [{id: owner, email: 'upgrade@example.test'}, {id: outsider, email: 'outsider@example.test'},
      {id: raceOwner, email: 'review-generation@example.test'}, {id: pendingOwner, email: 'pending-review@example.test'},
      {id: snoozeOwner, email: 'review-reminder@example.test'}],
    onMigration: async (name, context) => {
      client = context.client;
      report.migrations.push({name, sha256: createHash('sha256').update(await readFile(`supabase/migrations/${name}`)).digest('hex')});
      const checkpoint = checkpoints.get(name);
      if (!checkpoint) return;
      try {
        await check(checkpoint[0], checkpoint[1]);
        report.checkpoints.push({name, appliedMigrations: report.migrations.length});
      } finally { await clearIdentity(); }
    },
  });
  assert.equal(report.checkpoints.length, checkpoints.size);
  report.serverVersion = database.serverVersion;
  await check('115: the same previously rejected pause stops the original timer at the recorded time, preserving final settlement',async()=>{
    await verifySettledPlanPause({client,scalar,login},data.settledTimer);
    await clearIdentity();
  });
  await check('113: existing first corrections and unknown legacy attempts leave the retest cohort without changing answer or reward history', async () => {
    const {user,family,child} = data.reviewStatement;
    await login(user);
    await scalar("select public.verify_parent_pin($1,'2468')",[family]);
    const empty = {answered:0,correct:0,accuracy:null};
    for (const period of ['day','week','month']) {
      assert.deepEqual((await scalar('select public.learning_report($1,$2)',[child,period])).reviews,empty);
    }
    assert.deepEqual(await wallet(child),{coins:10,frozen:0,xp:30});
    await authorize();
    assert.deepEqual((await scalar("select public.learning_report($1,'week')",[data.reviewChild])).reviews,empty);
    await clearIdentity();
  });
  await check('111: upgrade repairs three provable windows, preserves eight historical or ambiguous rows and leaves receipts, wallet and replay intact', async () => {
    await verifyLegacyScheduleWindows(client, data.legacyWindows);
    await clearIdentity();
  });
  await check('109: original child PDF cleanup finishes on its existing lease; the empty tombstone fences the lost create receipt', async () => {
    const {user, child, question, id, cleanup, token, path} = data.childPdfCleanup;
    await login(user);
    const replay = () => client.query('select public.request_child_worksheet($1,$2,$3)', [child,[question],id]);
    await assert.rejects(replay(), {code:'PT410'});
    await asServiceRole();
    await scalar('select public.finish_cleanup_job($1,$2)', [cleanup,token]);
    assert.deepEqual(await scalar('select public.claim_cleanup_job($1,8)', [cleanup]), {id:cleanup,status:'completed'});
    assert.deepEqual((await client.query('select status,child_copy,config,question_ids,pdf_path,pages,byte_size,sha256 from public.worksheet_jobs where id=$1', [id])).rows,
      [{status:'deleted',child_copy:true,config:{},question_ids:[],pdf_path:path,pages:null,byte_size:null,sha256:null}]);
    await login(user);
    await assert.rejects(replay(), {code:'PT410'});
    await assert.rejects(client.query('select public.read_child_worksheet($1,$2)', [child,id]), {code:'42501'});
    await asServiceRole();
    await assert.rejects(client.query('select public.claim_child_worksheet_job($1,$2,$3)', [child,id,user]), {code:'42501'});
    assert.equal(await scalar('select count(*)::int from public.worksheet_items where worksheet_id=$1', [id]), 0);
    assert.equal(await scalar("select count(*)::int from public.audit_logs where action='worksheet.child_request' and target_id=$1", [id]), 1);
    assert.equal(await scalar("select count(*)::int from public.audit_logs where action='cleanup.completed' and target_id=$1", [cleanup]), 1);
    await clearIdentity();
    assert.equal(await scalar("select count(*)::int from storage.objects where bucket_id='worksheets' and name=$1", [path]), 0);
  });
  await check('an unconfirmed old preview can be refreshed and a previously accepted deletion keeps its original job', async () => {
    const {user,family,child,queuedJob,queuedQuestion,selected} = data.cleanupConfirmation;
    await login(user);
    await scalar("select public.verify_parent_pin($1,'2468')", [family]);
    const oldJob = await scalar('select to_jsonb(j) from public.cleanup_jobs j where id=$1', [queuedJob]);
    assert.deepEqual(oldJob.question_ids,[queuedQuestion]);
    assert.equal(oldJob.status,'queued');
    const preview = await scalar("select public.preview_question_cleanup($1,'questions',$2)", [child,[selected]]);
    assert.match(preview.preview_digest,/^[0-9a-f]{64}$/);
    const job = randomUUID();
    const args = [child,[selected],job,preview.preview_digest];
    assert.equal(await scalar("select public.request_question_cleanup_confirmed($1,'questions',$2,$3,'永久删除',$4)",args),job);
    assert.equal(await scalar("select public.request_question_cleanup_confirmed($1,'questions',$2,$3,'永久删除',$4)",args),job);
    assert.equal(await scalar('select count(*)::int from public.cleanup_jobs where id in ($1,$2)',[job,queuedJob]),2);
    const stillQueued = await scalar('select to_jsonb(j) from public.cleanup_jobs j where id=$1', [queuedJob]);
    assert.equal(stillQueued.status,'queued');
    assert.deepEqual(stillQueued.question_ids,[queuedQuestion]);
    await authorize();
  });
  await check('pre-upgrade review ledger keeps its identity, original question order, coins and pending amount', async () => {
    const {user, family, child, task, entry, prompts} = data.reviewStatement;
    await login(user);
    await scalar("select public.verify_parent_pin($1,'2468')", [family]);
    const load = () => scalar('select public.review_reward_statement($1,$2)', [child, entry.id]);
    const detail = await load();
    assert.deepEqual(detail.entry, {id:entry.id, asset_type:entry.asset_type, amount:entry.amount,
      source_type:entry.source_type, source_id:task});
    assert.deepEqual([...prompts].sort(), ['1 + 3','2 + 2']);
    assert.deepEqual(detail.items.map(item => [item.prompt,item.result,item.reward_coins,item.reward_xp]),
      prompts.map(prompt => [prompt,true,15,15]));
    assert.deepEqual(detail.totals, {earned_coins:30, earned_xp:30, credited_coins:10, credited_xp:30, pending_coins:20, rejected_coins:0});
    assert.deepEqual(await load(), detail);
    const page = await scalar("select public.economy_page($1,$2,'ledger')", [child, family]);
    assert.equal(page.items.find(row => row.id === entry.id).review_task_id, task);
    assert.deepEqual(await wallet(child), {coins:10, frozen:0, xp:30});
    await authorize();
  });
  await check('resubmitting the pre-upgrade offline answer with its original command ID settles it once as incorrect', async () => {
    const {user, child, answer} = data.pinyinOutbox;
    await login(user);
    const apply = command => scalar('select public.apply_task_command($1)', [command]);
    const result = await apply(answer);
    assert.equal(result.outcome, 'applied');
    assert.equal(result.review.task.status, 'completed');
    const item = result.review.items[0];
    assert.deepEqual([item.answer_text, item.answer_confidence, item.result], ['不知道', 1, false]);
    assert.deepEqual((await apply(answer)).review, result.review);
    assert.deepEqual(await wallet(child), {coins:0, frozen:0, xp:0});
    assert.equal(await scalar('select review_attempts from public.wrong_questions where id=$1', [answer.question_id]), 1);
    await authorize();
  });
  await check('existing task-push-v1 payload and running lease can still settle once after the queue upgrade', async () => {
    const {lease,message,child}=data.taskPush087;
    await clearIdentity();
    await client.query('set role service_role');
    const args=[lease.job_id,lease.lease_token];
    const current=await scalar('select public.authorize_task_push_job($1,$2)',args);
    assert.deepEqual(Object.keys(current.data).sort(),Object.keys(message.data).sort());
    for(const key of ['version','message_id','scope_nonce','scheduled_ms','settings_version']) assert.equal(current.data[key],message.data[key]);
    assert.equal(current.data.version,'task-push-v1');
    for(let i=0;i<2;i++) assert.equal((await scalar("select public.finish_task_push_job($1,$2,'accepted')",args)).status,'sent');
    await clearIdentity();
    assert.equal(await scalar('select count(*)::int from public.reminder_receipts where child_id=$1',[child]),0);
  });
  await check('historical empty windows survive upgrade and can be taken off sale, corrected and relisted', async () => {
    await login(pendingOwner);
    await scalar("select public.verify_parent_pin($1,'2468')", [data.pendingFamily]);
    const stored = () => scalar('select to_jsonb(r) from public.rewards r where id=$1', [data.zeroReward]);
    const original = await stored();
    assert.equal(original.active, true);
    assert.equal(original.available_from, original.available_until);
    const edit = config => scalar('select public.save_reward($1,$2,$3)', [data.pendingFamily, {...data.zeroWindow,...config}, data.zeroReward]);
    await edit({active:false});
    await edit({active:false, title:'Archived'});
    assert.equal((await stored()).active, false);
    await assert.rejects(edit({active:true}), /结束时间必须晚于开放时间/);
    await assert.rejects(edit({active:false,available_from:'2028-03-01T09:00Z',available_until:'2028-03-01T09:00Z'}), /结束时间必须晚于开放时间/);
    await edit({active:true, available_until:'2028-02-29T09:01Z'});
    assert.equal((await stored()).active, true);
  });
  await check('provider upgrade preserves OpenAI configuration, in-flight receipts and one shared family budget', async () => {
    await clearIdentity();
    assert.deepEqual(await scalar('select to_jsonb(c) from public.ai_gateway_config c'), data.aiConfig);
    await client.query("update public.ai_gateway_config set provider='deepseek',model='new-model',reserve_cents=57");
    await asServiceRole();
    const oldArgs = aiArgs(data.oldClaim.request_id);
    assert.equal((await scalar(legacyClaim, oldArgs)).status, 'running');
    const newArgs = aiArgs(randomUUID());
    const claim = await scalar(availableClaim, [...newArgs, ['openai','deepseek']]);
    assert.deepEqual([claim.status, claim.provider, claim.model], ['claimed','deepseek','new-model']);
    const replay = await scalar(availableClaim, [...newArgs, []]);
    assert.equal(replay.status, 'running');
    assert.equal(replay.token, undefined);
    const finish = 'select public.finish_ai_analysis($1,$2,$3)';
    const output = {model_version:'historical-model', prompt_version:data.oldClaim.prompt_version,
      confidence:0, raw_output:'', structured_output:{}, safety_flags:['refused']};
    await assert.rejects(client.query(finish, [oldArgs[3], data.oldClaim.token, {...output, model_version:claim.model}]), /invalid AI output/);
    await scalar(finish, [oldArgs[3], data.oldClaim.token, output]);
    const completed = await scalar(availableClaim, [...oldArgs, []]);
    assert.equal(completed.status, 'completed');
    assert.equal(completed.result.model_version, 'historical-model');
    await assert.rejects(client.query(availableClaim, [...aiArgs(randomUUID()), ['deepseek']]), /AI_LIMIT_REACHED/);
    await login(pendingOwner);
    const settings = await scalar('select public.read_ai_settings($1)', [data.pendingFamily]);
    assert.deepEqual([settings.requests, settings.reserved_cents], [2, 94]);
  });
  await check('an existing unstarted review detects pre-upgrade edits at first offline replay and freezes the refreshed key on retry', async () => {
    await login(raceOwner);
    const old = data.cachedReviewStart;
    const stale = await scalar('select public.apply_task_command($1)',[old]);
    assert.equal(stale.outcome,'conflict');
    assert.equal(stale.reason,'题目快照已改变，请重新加载复习');
    assert.equal(stale.review.task.id,old.task_id);
    assert.equal(stale.review.task.sync_version,old.expected_version+1);
    assert.equal(stale.review.items[0].prompt,'2 + 3');
    assert.equal(stale.review.items[0].accepted_answers,null);
    const start = {...old,command_id:randomUUID(),expected_version:stale.task.sync_version};
    assert.equal((await scalar('select public.apply_task_command($1)',[start])).outcome,'applied');
    const result = await scalar('select public.submit_review_answer($1,$2,$3,$4)',[old.task_id,data.editedQuestion,'5',randomUUID()]);
    assert.equal(result.items[0].result,true);
    assert.equal(result.task.status,'completed');
  });
  await check('retired parent endpoint and lease are fenced, supported registrations survive', async () => {
    await clearIdentity();
    const old = await scalar('select to_jsonb(d) from public.parent_push_devices d where device_id=$1',[data.retired]);
    assert.equal(old.state, 'disabled');
    assert.equal(old.intent_version, 3);
    for (const key of ['transport','registration_token','registration_hash','expires_at','prepared_until']) assert.equal(old[key], null);
    const job = await scalar('select to_jsonb(j) from public.parent_push_jobs j where id=$1',[data.pushJob]);
    assert.equal(job.state, 'queued');
    assert.equal(job.attempts, 0);
    for (const key of ['lease_token','lease_until','device_id','device_version','device_token_hash']) assert.equal(job[key], null);
    assert.equal((await scalar('select public.authorize_parent_push_job($1,$2)',[data.pushJob,data.pushLease])).status,'stale');
    assert.equal((await scalar("select public.finish_parent_push_job($1,$2,'accepted')",[data.pushJob,data.pushLease])).status,'stale');
    await assert.rejects(client.query("update public.parent_push_devices set transport='retired' where device_id=$1",[data.retired]),{code:'23514'});
    await assert.rejects(client.query("select public.claim_parent_push_jobs(1,'[\"retired\"]')"), /INVALID_PUSH_CLAIM/);
    const [next] = await scalar('select public.claim_parent_push_jobs(1,$1::jsonb)', [JSON.stringify(['apns'])]);
    assert.equal(next.job_id, data.pushJob);
    assert.notEqual(next.lease_token, data.pushLease);
    assert.equal(await scalar('select device_id from public.parent_push_jobs where id=$1',[data.pushJob]), data.apns);
  });
  await check('the historical zero-item review releases the date and a later due question is selected exactly once', async () => {
    await login(raceOwner);
    assert.equal(await scalar('select count(*)::int from public.task_instances where id=$1', [data.emptyReview]), 0);
    const review = await scalar('select public.generate_daily_wrong_review_task($1)', [data.raceChild]);
    const snapshot = await scalar('select public.load_review_task($1)', [review]);
    assert.deepEqual(snapshot.items.map(i => i.wrong_question_id), [data.lateQuestion]);
    assert.equal(await scalar('select public.generate_daily_wrong_review_task($1)', [data.raceChild]), review);
  });
  await check('the upgraded overview and pending-only page find the historical child submission', async () => {
    await login(pendingOwner);
    await scalar("select public.verify_parent_pin($1,'2468')", [data.pendingFamily]);
    const overview = await scalar('select public.family_overview($1)', [data.pendingFamily]);
    assert.equal(overview.children.find(c => c.child_id === data.pendingChild).pending_question_reviews, 1);
    const page = await scalar('select public.pending_child_question_submissions($1)', [data.pendingChild]);
    assert.deepEqual(page.items.map(row => [row.id, row.title, row.state]),
      [[data.pendingQuestionDraft, 'Historical pending question', 'pending']]);
    assert.equal(page.next_cursor, null);
  });
  await check('all captured historical fields survive the complete ordered upgrade', async () => {
    await clearIdentity();
    let compared = 0;
    for (const snapshot of saved) {
      const current = (await client.query(`select to_jsonb(t) as row from public.${snapshot.table} t where ${snapshot.condition}`, snapshot.parameters)).rows.map(row => row.row);
      const fields = Object.keys(snapshot.rows[0]).sort();
      const canonical = row => JSON.stringify(Object.fromEntries(fields.map(key => [key, row[key]])));
      assert.deepEqual(current.map(canonical).sort(), snapshot.rows.map(canonical).sort(), `Historical ${snapshot.table} changed`);
      compared += current.length;
    }
    report.historicalRowComparisons = compared;
    report.historicalTables = [...new Set(saved.map(snapshot => snapshot.table))].sort();
    await authorize();
  });
  await check('originals from before configurable retention survive upgrade and a real maintenance scan by default', async () => {
    await login(pendingOwner);
    await scalar("select public.verify_parent_pin($1,'2468')", [data.pendingFamily]);
    assert.deepEqual(await scalar('select public.get_original_image_retention($1)', [data.pendingFamily]),
      {family_id:data.pendingFamily,can_edit:true,retention_days:null,version:0});
    await asServiceRole();
    assert.equal(await scalar('select public.enqueue_expired_original_images()'),0);
    await clearIdentity();
    const {id,original,processed} = data.legacyPhoto;
    assert.equal(await scalar("select count(*)::int from storage.objects where bucket_id='wrong-question-images' and name=any($1)",[[original,processed]]),2);
    assert.equal(await scalar('select count(*)::int from public.cleanup_jobs where $1=any(draft_ids)',[id]),0);
  });
  await check('an older client can inspect, retry and cancel its original review reminder after upgrade', async () => {
    await login(snoozeOwner);
    assert.deepEqual(await scalar('select public.review_reminder_state($1)', [data.snoozeTask]), data.snooze);
    assert.deepEqual(await scalar('select public.set_review_reminder($1,30,$2,0)', [data.snoozeTask, data.snoozeKey]), data.snooze);
    const cancelKey = randomUUID();
    const cancel = () => scalar('select public.set_review_reminder($1,0,$2,1)', [data.snoozeTask, cancelKey]);
    const cancelled = await cancel();
    assert.equal(cancelled.revision, 2);
    assert.equal(cancelled.remind_at, null);
    assert.deepEqual(await cancel(), cancelled);
    assert.equal(await scalar("select count(*)::int from public.audit_logs where action='review_reminder_changed' and target_id=$1", [data.snoozeTask]), 2);
    await authorize();
  });
  await check('replaying a task completed before migration 009 adds no reward', async () => {
    const before = await wallet(data.child);
    const ledger = (await client.query('select id from public.ledger_entries where child_id=$1 order by id', [data.child])).rows;
    await scalar('select public.complete_task($1,$2)', [data.completed, data.completionKey]);
    await scalar('select public.complete_task($1,$2)', [data.completed, randomUUID()]);
    assert.deepEqual(await wallet(data.child), before);
    assert.deepEqual((await client.query('select id from public.ledger_entries where child_id=$1 order by id', [data.child])).rows, ledger);
  });
  await check('pre-upgrade offline commands and lease still settle exactly once', async () => {
    for (const command of [data.start, data.finish]) {
      assert.equal((await scalar('select public.apply_task_command($1)', [command])).outcome, 'applied');
    }
    const confirmed = await wallet(data.child);
    assert.deepEqual(confirmed, {coins: 150, frozen: 100, xp: 40});
    for (const command of [data.start, data.finish]) await scalar('select public.apply_task_command($1)', [command]);
    assert.deepEqual(await wallet(data.child), confirmed);
    assert.equal(await scalar('select count(*)::int from public.ledger_entries where source_id=$1', [data.pending]), 2);
  });
  await check('a previously unstarted zero-minimum task accepts its original check-off after upgrade', async () => {
    const {user,child,id,command} = data.untimed;
    await login(user,'checkoff-child-mode');
    const result = await scalar('select public.apply_task_command($1)', [command]);
    assert.equal(result.outcome,'applied'); assert.equal(result.task.started_at,null);
    assert.equal(result.task.accumulated_seconds,0); assert.equal(result.task.start_origin,'unknown');
    await scalar('select public.complete_task($1,$2)', [id,randomUUID()]);
    await scalar('select public.apply_task_command($1)', [command]);
    assert.deepEqual(await wallet(child), {coins:25,frozen:0,xp:20});
    await authorize();
  });
  await check('legacy review preserves answers, receipts and its original reward/completion rules', async () => {
    const task = await scalar('select to_jsonb(t) from public.task_instances t where id=$1', [data.review]);
    assert.equal(task.review_reward_policy, 1); assert.equal(task.review_auto_complete, false);
    const report = await scalar("select public.learning_report($1,'week')", [data.reviewChild]);
    assert.equal(report.mastery.current.total, 1); // The other historical item is a pinyin word.
    assert.equal(report.mastery.period.mastered_questions, 0); // The legacy answer has no frozen stage.
    assert.equal(await scalar('select answer_confidence from public.task_review_items where task_instance_id=$1 and wrong_question_id=$2', [data.review, data.math]), null);
    const before = await scalar('select to_jsonb(w) from public.wrong_questions w where id=$1', [data.math]);
    await scalar('select public.submit_review_answer($1,$2,$3,$4)', [data.review, data.math, '4', data.answerCommand]);
    assert.deepEqual(await scalar('select to_jsonb(w) from public.wrong_questions w where id=$1', [data.math]), before);
    await scalar('select public.submit_review_answer($1,$2,$3,$4,3::smallint)', [data.review, data.pinyin, 'chong2 qing4', randomUUID()]);
    assert.equal(await scalar('select status::text from public.task_instances where id=$1', [data.review]), 'in_progress');
    assert.deepEqual(await wallet(data.reviewChild), {coins: 0, frozen: 0, xp: 0});
    await scalar('select public.complete_task($1,$2)', [data.review, randomUUID()]);
    assert.deepEqual(await wallet(data.reviewChild), {coins: 10, frozen: 0, xp: 10});
    await scalar('select public.complete_task($1,$2)', [data.review, randomUUID()]);
    assert.equal(await scalar('select count(*)::int from public.ledger_entries where source_id=$1', [data.review]), 2);
    const entry = await scalar("select id from public.ledger_entries where source_id=$1 and asset_type='xp'", [data.review]);
    const statement = await scalar('select public.review_reward_statement($1,$2)', [data.reviewChild,entry]);
    assert.equal(statement.task.review_reward_policy, 1);
    assert.deepEqual(statement.items.map(i => [i.reward_coins,i.reward_xp]), [[null,null],[null,null]]);
    assert.deepEqual(statement.totals, {earned_coins:10, earned_xp:10, credited_coins:10, credited_xp:10, pending_coins:0, rejected_coins:0});
  });
  await check('approved legacy redemption fulfills without refreezing or duplicate spending', async () => {
    await authorize();
    await scalar("select public.transition_redemption($1,'fulfill','Upgrade verified')", [data.redemption]);
    await scalar("select public.transition_redemption($1,'fulfill','Upgrade verified')", [data.redemption]);
    assert.deepEqual(await wallet(data.child), {coins: 150, frozen: 0, xp: 40});
    assert.equal(await scalar("select count(*)::int from public.ledger_entries where source_id=$1 and source_type='redemption_spend'", [data.redemption]), 1);
    for (const child of [data.child, data.reviewChild]) await scalar('select public.reconcile_wallet($1)', [child]);
  });
  await check('the pre-upgrade ledger entry opens its original redemption after fulfillment', async () => {
    await authorize();
    const page = await scalar("select public.economy_page($1,$2,'ledger')", [data.child, data.family]);
    const historical = data.legacyFreeze;
    const current = page.items.find(row => row.id === historical.id);
    assert.deepEqual(current, {...historical, reward_title:'Family reading'});
    const settled = page.items.find(row => row.source_id === data.redemption && row.source_type === 'redemption_spend');
    for (const entry of [current, settled]) {
      const result = await scalar('select public.redemption_ledger_details($1,$2)', [data.child, entry.id]);
      assert.equal(result.entry.id, entry.id);
      assert.equal(result.entry.source_id, data.redemption);
      const claim = result.redemption;
      assert.deepEqual([claim.id, claim.reward_title, claim.reward_rules, claim.frozen_amount, claim.status],
        [data.redemption, 'Family reading', '周末一起阅读', 100, 'fulfilled']);
    }
  });
  await check('historical queued PDF upgrades renderer on claim without changing its frozen contents', async () => {
    const before = await scalar('select to_jsonb(j) from public.worksheet_jobs j where id=$1', [data.worksheet]);
    assert.equal(before.renderer_version, 'a4-v1');
    const claim = await scalar('select public.claim_worksheet($1)', [data.worksheet]);
    assert.equal(claim.status, 'claimed');
    assert.deepEqual(claim.snapshot.items.map(row => row.question_id), [data.pinyin, data.math]);
    assert.deepEqual(claim.snapshot.config, before.config);
    assert.deepEqual(claim.snapshot.items.map(row => row.accepted_answers), [['chóng qìng'], ['4']]);
    const after = await scalar('select to_jsonb(j) from public.worksheet_jobs j where id=$1', [data.worksheet]);
    assert.equal(after.renderer_version, RENDERER_VERSION); assert.equal(after.pdf_path, before.pdf_path);
    assert.equal(after.expires_at, before.expires_at);
  });
  await check('v2, v3 and v4 published PDFs and live leases keep their version; unclaimed worksheets take the current renderer', async () => {
    await login(raceOwner);
    const family = await scalar('select family_id from public.children where id=$1', [data.pendingReviewChild]);
    await scalar("select public.verify_parent_pin($1,'2468')", [family]);
    assert.equal(historicalWorksheets.length, 9);
    for (const prior of historicalWorksheets) {
      await assert.rejects(client.query('select public.read_child_worksheet($1,$2)',[prior.child_id,prior.id]),{code:'42501'});
      const result = await scalar('select public.claim_worksheet($1)', [prior.id]);
      const current = await scalar('select to_jsonb(j) from public.worksheet_jobs j where id=$1', [prior.id]);
      assert.equal(current.child_copy,false);
      if (prior.status === 'queued') {
        assert.equal(result.status, 'claimed');
        assert.equal(current.renderer_version, RENDERER_VERSION);
        assert.equal(current.pdf_path, prior.pdf_path);
        assert.deepEqual(current.question_ids, prior.question_ids);
      } else {
        assert.equal(result.status, prior.status);
        assert.deepEqual(current, {...prior,child_copy:false});
      }
    }
    await authorize();
  });
  await check('original adjustment actor/time/reason are readable through the new PIN-protected API', async () => {
    const id = await scalar("select id from public.ledger_entries where source_id=$1 and asset_type='coin'", [data.adjustment]);
    const details = await scalar('select public.wallet_adjustment_details($1,$2)', [data.child, id]);
    assert.equal(details.audit.reason, 'Historical adjustment');
    assert.equal(details.audit.actor.is_self, true); assert.ok(details.audit.created_at);
    await login(owner, randomUUID());
    await assert.rejects(client.query('select public.wallet_adjustment_details($1,$2)', [data.child, id]));
    await authorize();
  });
  await check('new reviews after upgrade use stage rewards, confidence and automatic completion', async () => {
    const child = await scalar("select public.create_child($1,'New child',2::smallint)", [data.family]);
    const question = await scalar('select public.save_review_question($1,$2)', [child,
      {kind: 'question', subject: 'math', prompt: '3 + 3 = ?', answers: ['6']}]);
    const review = await scalar('select public.generate_daily_wrong_review_task($1)', [child]);
    const row = await scalar('select to_jsonb(t) from public.task_instances t where id=$1', [review]);
    assert.equal(row.review_reward_policy, 2); assert.equal(row.review_auto_complete, true);
    await scalar('select public.start_task($1)', [review]);
    await scalar('select public.submit_review_answer($1,$2,$3,$4,2::smallint)', [review, question, '6', randomUUID()]);
    assert.equal(await scalar('select status::text from public.task_instances where id=$1', [review]), 'completed');
    assert.deepEqual(await wallet(child), {coins: 15, frozen: 0, xp: 15});
  });
  await check('unrelated account cannot read or operate upgraded historical family data', async () => {
    await login(outsider);
    for (const table of ['children', 'task_instances', 'wrong_questions', 'wallets', 'ledger_entries', 'redemptions', 'worksheet_jobs']) {
      assert.equal(await scalar(`select count(*)::int from public.${table}`), 0, table);
    }
    await assert.rejects(client.query('select public.task_sync_snapshot($1)', [data.child]));
    await assert.rejects(client.query('select public.claim_worksheet($1)', [data.worksheet]));
  });
  report.status = 'validated';
} catch (error) {
  report.status = 'failed'; report.failure = error.code ?? error.name;
  throw error;
} finally {
  try { if (database) { await database.client.end(); await database.postgres.stop(); report.databaseStopped = true; } }
  catch (error) { report.status = 'cleanup_failed'; report.failure = error.code ?? error.name; throw error; }
  finally { await saveReport(); }
}
report.passed = true; report.status = 'complete'; await saveReport();
console.log(`Database upgrade passed: ${report.checks.length} checks; ${report.checkpoints.length} populated checkpoints; ${report.migrations.length} migrations.`);
