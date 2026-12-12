import assert from 'node:assert/strict';
import {access, mkdir, mkdtemp, readFile, readdir, realpath, rename, rm, symlink, unlink, writeFile} from 'node:fs/promises';
import {spawnSync} from 'node:child_process';
import {createServer} from 'node:http';
import {tmpdir} from 'node:os';
import {dirname, join, resolve} from 'node:path';
import {test} from 'node:test';
import {configureLocalAiGateway, localControlInvocation, localRetentionMaintenance, parseLocalStartOptions, scheduleLocalSessionEnd, startLocalMaintenance, stopLocalSession, takeLocalAiConfiguration} from './local_backend.mjs';
import {startTestDatabase} from './fixtures/database.mjs';
import {closeServer, freePort, listen, localProcess, signedJwt} from './fixtures/http_test_tools.mjs';
import {initializeLocalBucket} from './fixtures/storage_backend.mjs';
import {initializingTrialDatabase, localSessionKeys, openLocalTrial} from './fixtures/local_trial.mjs';

const daySeconds = 86400;
const claims = jwt => JSON.parse(Buffer.from(jwt.split('.')[1], 'base64url').toString());

test('a custom trial directory is explicit to persistent start and rejects unrecognized or linked locations', async t => {
  const root = await mkdtemp(join(await realpath(tmpdir()), 'lp-trial-options-'));
  t.after(() => rm(root, {recursive:true,force:true}));
  const selected = join(root,'new volume'), generated = join(root,'generated');
  const options = ['--trial-directory',selected];
  assert.deepEqual(parseLocalStartOptions([]), {keepData:false,trialDirectory:undefined});
  assert.deepEqual(parseLocalStartOptions(['--keep-data']), {keepData:true,trialDirectory:undefined});
  assert.deepEqual(parseLocalStartOptions([...options,'--keep-data']), {keepData:true,trialDirectory:selected});
  for (const args of [options,['--keep-data','--trial-directory'],['--keep-data','--trial-directory',' '],
    ['--keep-data','--keep-data'],['--keep-data',...options,...options]]) assert.throws(() => parseLocalStartOptions(args));
  for (const args of [['start',...options],['status',...options],['stop',...options],['mail','a@example.test',...options]]) {
    const result = spawnSync(process.execPath,[resolve('scripts/local_backend.mjs'),...args],{cwd:root,encoding:'utf8',windowsHide:true});
    assert.notEqual(result.status,0); assert.match(result.stderr,/requires --keep-data|Usage:/);
  }
  if (process.platform === 'win32') {
    const result = spawnSync('pwsh',['-NoProfile','-File',resolve('scripts/local_backend.ps1'),'-NodeBinary',process.execPath,
      '-TrialDirectory',selected],{cwd:root,encoding:'utf8',windowsHide:true});
    assert.notEqual(result.status,0); assert.match(result.stderr,/requires start -KeepData/);
  }
  assert.deepEqual(await readdir(root),[]);
  await mkdir(selected); await mkdir(generated);
  const open = path => openLocalTrial(path,generated,true,{explicitDirectory:true});
  await assert.rejects(open(selected),/Unrecognized local trial directory/);
  await writeFile(join(selected,'keep.txt'),'untouched');
  await assert.rejects(open(selected),/Unrecognized local trial directory/);
  const link=join(root,'linked');
  await symlink(selected,link,process.platform==='win32'?'junction':'dir');
  await assert.rejects(open(link),/Invalid local trial directory/);
  assert.deepEqual(await readdir(selected),['keep.txt']);
  assert.deepEqual(await readdir(generated),[]);
  const beneathAlias=await open(join(link,'child'));
  assert.equal(beneathAlias.database,join(selected,'child','database'));
  await symlink(selected,join(selected,'child','storage'),process.platform==='win32'?'junction':'dir');
  await assert.rejects(open(join(link,'child')),/Linked local trial files or directories/);
  assert.equal(await readFile(join(selected,'keep.txt'),'utf8'),'untouched');
  if (process.platform === 'win32') {
    const capture=join(root,'capture.ps1'), resultPath=join(root,'captured.json');
    await writeFile(capture,'ConvertTo-Json -InputObject @($args) -Compress | Set-Content -LiteralPath $env:LP_TEST_TRIAL_ARGS -Encoding utf8; exit 0');
    for (const file of ['postgrest-16.2/postgrest.exe','supabase-auth-source/auth-2.196.0/auth.exe',
      'supabase-storage-source/storage-1.72.1','minio-2025-09-07/minio.exe']) {
      await mkdir(dirname(join(root,file)),{recursive:true}); await writeFile(join(root,file),'');
    }
    const relativePath='family data 新';
    const run=spawnSync('pwsh',['-NoProfile','-File',resolve('scripts/local_backend.ps1'),'-NodeBinary',capture,
      '-ToolsRoot',root,'-KeepData','-TrialDirectory',relativePath],{cwd:root,encoding:'utf8',windowsHide:true,
      env:{...process.env,LP_TEST_TRIAL_ARGS:resultPath}});
    assert.equal(run.status,0,run.stderr);
    assert.deepEqual(JSON.parse(await readFile(resultPath,'utf8')),['scripts/local_backend.mjs','start','--keep-data',
      '--trial-directory',join(root,relativePath)]);
  }
});

test('minute jobs run independently, retry a failed job and finish outstanding dispatches on stop', async t => {
  const settle = () => new Promise(resolve => setImmediate(resolve));
  t.mock.timers.enable({apis: ['setInterval']});
  // Node 22 emits the timer API warning on the next tick, before any job runs.
  await settle();
  const errors = t.mock.method(console, 'error', () => {});
  const held = Promise.withResolvers();
  const calls = {busy: 0, retry: 0, healthy: 0};
  const stop = startLocalMaintenance(new Map([
    ['busy', () => { calls.busy++; return held.promise; }],
    ['retry', () => {
      if (++calls.retry === 1) throw Object.assign(new Error('synthetic job failure'), {code: 'SYNTHETIC'});
    }],
    ['healthy', () => { calls.healthy++; }],
  ]));
  await settle();
  assert.deepEqual(calls, {busy: 1, retry: 1, healthy: 1});
  assert.deepEqual(errors.mock.calls.map(call => call.arguments), [['Local maintenance failed:', 'retry', 'SYNTHETIC']]);
  t.mock.timers.tick(60000);
  await settle();
  assert.deepEqual(calls, {busy: 1, retry: 2, healthy: 2});
  assert.equal(errors.mock.callCount(), 1);
  let stopped = false;
  const closing = stop().then(() => { stopped = true; });
  t.mock.timers.tick(60000);
  await settle();
  assert.equal(stopped, false);
  assert.deepEqual(calls, {busy: 1, retry: 2, healthy: 2});
  held.resolve();
  await closing;
});

test('local AI requires explicit valid operator settings and takes model secrets out of the inherited environment', () => {
  const secrets = {DEEPSEEK_API_KEY:'synthetic-key', OPENAI_API_KEY:'unrelated-key'};
  const otherServices = {...secrets, LOCAL_AI_MODEL:'operator-model', LOCAL_AI_RESERVE_CENTS:'300'};
  assert.equal(takeLocalAiConfiguration(otherServices), null);
  assert.equal(otherServices.DEEPSEEK_API_KEY, undefined);
  assert.equal(otherServices.OPENAI_API_KEY, undefined);
  const input = {...otherServices, ...secrets, LOCAL_AI_PROVIDER:'deepseek'};
  for (const override of [{LOCAL_AI_PROVIDER:'unrecognized'}, {LOCAL_AI_MODEL:''}, {LOCAL_AI_MODEL:'unusable model'},
    {LOCAL_AI_RESERVE_CENTS:'0'}, {LOCAL_AI_RESERVE_CENTS:'30001'}, {LOCAL_AI_RESERVE_CENTS:'1.5'}, {DEEPSEEK_API_KEY:''}]) {
    const env = {...input,...override};
    assert.throws(() => takeLocalAiConfiguration(env), /LOCAL_AI_|DEEPSEEK_API_KEY/);
    assert.equal(env.DEEPSEEK_API_KEY, undefined);
  }
  assert.deepEqual(takeLocalAiConfiguration(input), {provider:'deepseek',model:'operator-model',reserveCents:300,key:'synthetic-key'});
  assert.equal(input.DEEPSEEK_API_KEY, undefined);
  assert.equal(input.OPENAI_API_KEY, undefined);
});

test('a retained local AI gateway applies this launch configuration and clears a previous opt-in on restart', async t => {
  const build = join(await realpath(process.cwd()), 'build');
  await mkdir(build, {recursive:true});
  const scratch = await mkdtemp(join(build, 'learning-planet-ai-gateway-'));
  const cluster = join(scratch, 'cluster');
  let db;
  async function stop() {
    if (!db) return;
    await db.client.end(); await db.postgres.stop(); db=undefined;
  }
  t.after(async () => { await stop(); await rm(scratch,{recursive:true,force:true}); });
  const row = async () => (await db.client.query('select enabled,provider,model,reserve_cents from public.ai_gateway_config')).rows[0];
  db = await startTestDatabase({port:await freePort(),persistentDirectory:cluster});
  const defaults = await row();
  assert.equal(defaults.enabled,false);
  await configureLocalAiGateway(db.client, {provider:'deepseek',model:'synthetic-model',reserveCents:30000,key:'never-stored'});
  assert.deepEqual(await row(),{enabled:true,provider:'deepseek',model:'synthetic-model',reserve_cents:30000});
  await stop();
  db = await startTestDatabase({port:await freePort(),persistentDirectory:cluster,requireExisting:true});
  assert.equal((await row()).enabled,true);
  await configureLocalAiGateway(db.client,null);
  assert.deepEqual(await row(),defaults);
});

test('local maintenance retries contended retention separately and purges only expired records each UTC day', async t => {
  const owner = '00000000-0000-4000-8000-000000000001';
  const {client, postgres} = await startTestDatabase({port: await freePort(), users: [{id: owner, email: 'retention@example.test'}]});
  t.after(async () => { await client.end(); await postgres.stop(); });
  const {id: family} = (await client.query("insert into public.families(name,owner_user_id) values('Trial',$1) returning id", [owner])).rows[0];
  const {id: child} = (await client.query("insert into public.children(family_id,nickname,grade) values($1,'Child',1) returning id", [family])).rows[0];
  async function seed(receiptDays, counterDays, intervalDays) {
    await client.query(`insert into public.runtime_diagnostic_receipts(owner_id,event_id,payload,received_at)
      values($1,gen_random_uuid(),'{}',now()-make_interval(days=>$2))`, [owner, receiptDays]);
    await client.query(`insert into public.runtime_diagnostic_daily values
      ((now() at time zone 'UTC')::date-$1::int,'client','api','database','ok','none',0,1)`, [counterDays]);
    await client.query(`insert into public.parent_configuration_intervals
      (owner_id,event_id,child_id,family_id,kind,started_at,ended_at,payload_hash)
      values($1,gen_random_uuid(),$2,$3,'task',now()-make_interval(days=>$4)-interval '1 second',now()-make_interval(days=>$4),'fixture')`,
    [owner, child, family, intervalDays]);
  }
  const counts = async () => (await client.query(`select
    (select count(*)::int from public.runtime_diagnostic_receipts) receipts,
    (select count(*)::int from public.runtime_diagnostic_daily) counters,
    (select count(*)::int from public.parent_configuration_intervals) intervals`)).rows[0];
  const keep = {receipts: 1, counters: 1, intervals: 1}, both = {receipts: 2, counters: 2, intervals: 2};
  await seed(8, 89, 89);
  await seed(10, 90, 91);
  const tick = localRetentionMaintenance(postgres);
  const today = new Date('2026-01-01T23:58:00Z');
  const failure = t.mock.method(console, 'error', () => {});
  await client.query('begin; lock table public.parent_configuration_intervals in access exclusive mode');
  try {
    const pending = tick(today);
    assert.equal(tick(today), pending);
    assert.equal((await client.query('select 1 as active')).rows[0].active, 1);
    await pending;
    assert.deepEqual(failure.mock.calls.map(call => call.arguments), [['Local retention maintenance failed:', '55P03']]);
  } finally { await client.query('rollback'); }
  assert.deepEqual(await counts(), both);
  await tick(today);
  assert.deepEqual(await counts(), keep);
  await seed(10, 90, 91);
  await tick(new Date('2026-01-01T23:59:00Z'));
  assert.deepEqual(await counts(), both);
  await tick(new Date('2026-01-02T00:00:00Z'));
  assert.deepEqual(await counts(), keep);
  const survivors = (await client.query(`select
    (select count(*)::int from public.runtime_diagnostic_receipts where received_at >= now()-interval '9 days') receipts,
    (select count(*)::int from public.runtime_diagnostic_daily where day = (now() at time zone 'UTC')::date-89) counters,
    (select count(*)::int from public.parent_configuration_intervals where ended_at >= now()-interval '90 days') intervals`)).rows[0];
  assert.deepEqual(survivors, keep);
  assert.equal(failure.mock.callCount(), 1);
});

test('daily retention waits run concurrently and release every database connection before shutdown', async () => {
  const releases = [];
  let closed = 0;
  const run = localRetentionMaintenance({getPgClient() {
    return {
      async connect() {},
      query() {
        const waiting = Promise.withResolvers();
        releases.push(waiting.resolve);
        return waiting.promise;
      },
      async end() { closed++; },
    };
  }});
  const now = new Date('2026-12-01T12:00:00Z');
  const sweep = run(now);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(releases.length, 5);
  assert.equal(run(now), sweep);
  for (const release of releases) release();
  await sweep;
  assert.equal(closed, 5);
  const again = run(now);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(releases.length, 6);
  releases.at(-1)();
  await again;
  assert.equal(closed, 6);
});

test('local minute maintenance expires AI content after the daily sweep, with the gateway off', async t => {
  const owner = '00000000-0000-4000-8000-000000000002';
  const {client, postgres} = await startTestDatabase({port: await freePort(), users: [{id: owner, email: 'family@example.test'}]});
  t.after(async () => { await client.end(); await postgres.stop(); });
  const {id: family} = (await client.query("insert into public.families(name,owner_user_id) values('AI trial',$1) returning id", [owner])).rows[0];
  const {id: child} = (await client.query("insert into public.children(family_id,nickname,grade) values($1,'Child',2) returning id", [family])).rows[0];
  assert.equal((await client.query('select enabled from public.ai_gateway_config where singleton')).rows[0].enabled, false);
  const tick = localRetentionMaintenance(postgres);
  const today = new Date('2026-12-01T07:00:00Z');
  await tick(today);
  await client.query(`insert into public.ai_analysis_requests
      (id,family_id,child_id,owner_id,input_hash,policy_version,purpose,state,expires_at,result)
    select gen_random_uuid(),$1,$2,$3,purpose,1,purpose,state,now()+lifetime,result
      from (values
        ('classification','completed',interval '-1 second','{"answer":"synthetic"}'::jsonb),
        ('weekly_report','running',interval '-1 second','{"evidence":[1]}'::jsonb),
        ('similar','completed',interval '1 day','{"answer":"kept"}'::jsonb)
      ) rows(purpose,state,lifetime,result)`, [family, child, owner]);
  const failure = t.mock.method(console, 'error', () => {});
  await client.query('begin; lock table public.ai_analysis_requests in access exclusive mode');
  try {
    const pending = tick(today);
    assert.equal(tick(today), pending);
    await pending;
  } finally { await client.query('rollback'); }
  const expiredCount = () => client.query("select id from public.ai_analysis_requests where state='expired'");
  assert.equal((await expiredCount()).rowCount, 0);
  await tick(new Date('2026-12-01T07:01:00Z'));
  assert.deepEqual((await client.query('select purpose,state,result from public.ai_analysis_requests order by purpose')).rows, [
    {purpose:'classification', state:'expired', result:null},
    {purpose:'similar', state:'completed', result:{answer:'kept'}},
    {purpose:'weekly_report', state:'expired', result:null},
  ]);
  assert.deepEqual(failure.mock.calls.map(call => call.arguments.at(-1)), ['55P03']);
});

test('a persistent session and its worker credential remain active after the first 24 hours', t => {
  const createdAt = 1800000000, credentials = {createdAt, secret: 'x'.repeat(64)};
  t.mock.timers.enable({apis: ['Date', 'setTimeout'], now: createdAt * 1000});
  const keys = localSessionKeys(credentials, true);
  let ended = false;
  const cancel = scheduleLocalSessionEnd(keys.expiresAt, () => { ended = true; });
  // Request at 23:55, eligible after the ten-minute cancellation window.
  t.mock.timers.tick((daySeconds + 5 * 60) * 1000);
  assert.equal(ended, false);
  const worker = claims(keys.service);
  assert.equal(worker.role, 'service_role');
  assert.ok(worker.exp > Date.now() / 1000);
  assert.equal(worker.exp, createdAt + 3650 * daySeconds);
  const restarted = localSessionKeys(credentials, true);
  assert.equal(restarted.anon, signedJwt(credentials.secret, {role: 'anon', iat: createdAt, exp: worker.exp}));
  assert.equal(restarted.anon, keys.anon);
  assert.equal(claims(restarted.service).exp, worker.exp);
  cancel();
  t.mock.timers.tick((worker.exp - createdAt) * 1000);
  assert.equal(ended, false);
});

test('bounded timer chunks recheck the fixed profile expiry across restarts', t => {
  const createdAt = 1800000000, expiresAt = createdAt + 3650 * daySeconds;
  const credentials = {createdAt, secret: 'x'.repeat(64)};
  const maxDelay = 0x7fffffff;
  t.mock.timers.enable({apis: ['Date', 'setTimeout'], now: expiresAt * 1000 - maxDelay - 30001});
  const scheduled = t.mock.method(globalThis, 'setTimeout');
  const keys = localSessionKeys(credentials, true);
  assert.equal(keys.expiresAt, expiresAt);
  let expirations = 0;
  const cancel = scheduleLocalSessionEnd(keys.expiresAt, () => { expirations++; });
  assert.equal(scheduled.mock.calls.at(-1).arguments[1], maxDelay);
  t.mock.timers.tick(maxDelay);
  assert.equal(expirations, 0);
  assert.equal(scheduled.mock.calls.at(-1).arguments[1], 30001);
  cancel(); // An operator restarts the service with only 30s remaining.
  for (const keepData of [true, false]) {
    const reopened = localSessionKeys(credentials, keepData);
    assert.equal(reopened.expiresAt, expiresAt);
    assert.equal(claims(reopened.service).exp, expiresAt);
    scheduleLocalSessionEnd(reopened.expiresAt, () => { expirations++; });
  }
  t.mock.timers.tick(30000);
  assert.equal(expirations, 0);
  t.mock.timers.tick(1);
  assert.equal(expirations, 2);
  assert.throws(() => localSessionKeys(credentials, true), /expired/);
});

test('a temporary session retains its one-day limit and the same public APK key', t => {
  const now = 1800000000, credentials = {createdAt: now - 7 * daySeconds, secret: 'x'.repeat(64)};
  t.mock.timers.enable({apis: ['Date', 'setTimeout'], now: now * 1000});
  const keys = localSessionKeys(credentials, false);
  assert.equal(keys.anon, localSessionKeys(credentials, true).anon);
  assert.equal(claims(keys.anon).role, 'anon');
  assert.equal(keys.expiresAt, now + daySeconds);
  assert.equal(claims(keys.service).exp, keys.expiresAt);
  let ended = false;
  scheduleLocalSessionEnd(keys.expiresAt, () => { ended = true; });
  t.mock.timers.tick(daySeconds * 1000 - 1);
  assert.equal(ended, false);
  t.mock.timers.tick(1);
  assert.equal(ended, true);
});

async function trialPaths(t) {
  const directory = await mkdtemp(join(tmpdir(), 'learning-planet-profile-'));
  t.after(() => rm(directory, {recursive: true, force: true}));
  const generated = join(directory, 'generated'), trial = join(directory, 'trial');
  await mkdir(generated);
  return {trial, cached: join(generated, 'credentials.json'), profile: join(trial, 'profile.json'),
    open: keepData => openLocalTrial(trial, generated, keepData)};
}

test('opt-in trial adopts the APK key and recovers it after generated files are cleared', async t => {
  const {open, trial, cached, profile} = await trialPaths(t);
  const original = await open(false);
  await assert.rejects(access(trial), {code: 'ENOENT'});
  const first = await open(true);
  assert.deepEqual(first.credentials, original.credentials);
  assert.equal(first.requireExisting, false);
  assert.equal((await open(true)).requireExisting, false);
  await first.markReady();
  const saved = await readFile(profile, 'utf8');
  for (const keepData of [false, true]) {
    await unlink(cached);
    const reopened = await open(keepData);
    assert.deepEqual(reopened.credentials, original.credentials);
    assert.deepEqual(JSON.parse(await readFile(cached, 'utf8')), original.credentials);
    assert.equal(await readFile(profile, 'utf8'), saved);
    assert.equal(reopened.requireExisting, keepData ? true : undefined);
  }
});

test('a mismatched key and an incomplete trial are preserved for recovery', async t => {
  const {open, trial, cached, profile} = await trialPaths(t);
  await mkdir(trial);
  await assert.rejects(open(true), /Unrecognized local trial/);
  await assert.rejects(access(cached), {code: 'ENOENT'});
  await writeFile(profile, JSON.stringify({version: 9, ready: true}));
  await assert.rejects(open(true), /Unsupported local trial/);
  const credentials = {secret: 'x'.repeat(64), createdAt: Math.floor(Date.now() / 1000)};
  const original = JSON.stringify({version: 1, ready: true, credentials});
  await writeFile(profile, original);
  const different = JSON.stringify({...credentials, secret: 'y'.repeat(64)});
  await writeFile(cached, different);
  await assert.rejects(open(true), /signing configuration differ/);
  assert.equal(await readFile(cached, 'utf8'), different);
  assert.equal(await readFile(profile, 'utf8'), original);
});

test('retry preserves unfamiliar files, process locks and previously published family directories', async t => {
  const {open, trial} = await trialPaths(t);
  const first = await open(true), db = first.database, data = join(db, 'data');
  await mkdir(data, {recursive: true});
  const marker = join(db, 'initializing-cluster'), lock = join(data, 'postmaster.pid');
  await writeFile(marker, 'not this application');
  await assert.rejects(open(true), /Unrecognized first trial initialization/);
  await writeFile(marker, initializingTrialDatabase);
  const unknown = join(db, 'other-files');
  await writeFile(unknown, 'keep');
  await assert.rejects(open(true), /Unrecognized first trial initialization/);
  assert.equal(await readFile(unknown, 'utf8'), 'keep');
  await unlink(unknown);
  await writeFile(lock, 'still in use');
  await assert.rejects(open(true), /process lock/);
  await unlink(lock);
  await writeFile(join(data, 'customer-file'), 'keep');
  await assert.rejects(open(true), /Unrecognized unfinished PostgreSQL data/);
  assert.equal(await readFile(join(data, 'customer-file'), 'utf8'), 'keep');
  await unlink(join(data, 'customer-file'));
  await open(false);
  assert.deepEqual((await readdir(trial)).sort(), ['database', 'profile.json']);
  await first.markReady();
  assert.equal((await open(true)).requireExisting, true);
  assert.deepEqual((await readdir(trial)).sort(), ['database', 'profile.json']);
  assert.equal(await readFile(marker, 'utf8'), initializingTrialDatabase);
});

test('a completed but unpublished first database reopens its original cluster and verifies its pending identity', async t => {
  const build = join(await realpath(process.cwd()), 'build');
  await mkdir(build, {recursive: true});
  const scratch = await mkdtemp(join(build, 'trial-marker-'));
  const root = join(scratch, 'trial'), config = join(scratch, 'config');
  await mkdir(config);
  const open = () => openLocalTrial(root, config, true);
  const start = async trial => startTestDatabase({
    port: await freePort(), persistentDirectory: trial.database, requireExisting: trial.requireExisting,
  });
  const first = await open();
  const marker = join(first.database, 'learning-planet-cluster.json');
  const pending = join(first.database, 'initializing-cluster');
  let db;
  async function stop() {
    if (!db) return;
    await db.client.end();
    await db.postgres.stop();
    db = undefined;
  }
  t.after(async () => {
    await stop();
    await rm(scratch, {recursive: true, force: true});
  });
  db = await start(first);
  await db.client.query("insert into auth.users values ('30303030-0000-4000-8000-000000000003','marker@example.test')");
  await stop();

  // Recreate the precise state after writing the identity and before its final rename.
  const original = await readFile(marker, 'utf8'), record = JSON.parse(original);
  await rename(marker, pending);
  assert.deepEqual((await open()).credentials, first.credentials);
  const lock = join(first.database, 'data', 'postmaster.pid');
  await writeFile(lock, 'unknown owner');
  await assert.rejects(open(), /process lock/);
  await unlink(lock);
  await writeFile(pending, JSON.stringify({...record, extra: 'unknown'}));
  await assert.rejects(open(), /Unrecognized/);
  await writeFile(pending, JSON.stringify({...record, engine: 'different'}));
  await assert.rejects(start(await open()), /Incompatible/);
  const wrongIdentity = (BigInt(record.systemIdentifier) + 1n).toString();
  await writeFile(pending, JSON.stringify({...record, systemIdentifier: wrongIdentity}));
  await assert.rejects(start(await open()), /identity mismatch/);
  await assert.rejects(access(marker), {code: 'ENOENT'});

  await writeFile(pending, original);
  const retry = await open();
  db = await start(retry);
  assert.equal(db.restored, true);
  assert.equal((await db.client.query('select email from auth.users')).rows[0].email, 'marker@example.test');
  assert.equal(await readFile(marker, 'utf8'), original);
  await assert.rejects(access(pending), {code: 'ENOENT'});
  assert.deepEqual((await readdir(root)).sort(), ['database', 'profile.json']);
  await retry.markReady();
  await stop();

  // A published family missing its marker must not adopt a replacement.
  await rename(marker, pending);
  const published = await open();
  assert.equal(published.requireExisting, true);
  await assert.rejects(start(published), /Unrecognized or incomplete/);
  assert.equal(await readFile(pending, 'utf8'), original);
});

async function withProbe(handler, check) {
  const server = createServer(handler);
  await listen(server);
  const process = localProcess(globalThis.process.execPath,
    ['-e', 'setInterval(() => {}, 1000)'], {name: 'Startup fixture'});
  try { await check(process, `http://127.0.0.1:${server.address().port}/status`); }
  finally { await process.stop(); await closeServer(server); }
}

test('readiness waits for a successful HTTP response', async () => {
  let attempts = 0;
  await withProbe((_, response) => {
    response.writeHead(++attempts < 2 ? 503 : 200); response.end();
  }, async (process, url) => {
    const result = await process.ready(url, {timeoutMs: 2000});
    assert.equal(attempts, 2);
    assert.ok(result.elapsedMs >= 200);
  });
});

test('readiness reports status and deadline without response contents', async t => {
  // Keep this diagnostic assertion independent of a final socket request racing
  // the deadline. Real HTTP retry and response timeout behavior is covered below.
  const fetch = t.mock.method(globalThis, 'fetch', async () =>
    new Response('private-response', {status: 503}));
  const process = localProcess(globalThis.process.execPath,
    ['-e', 'setInterval(() => {}, 1000)'], {name: 'Startup fixture'});
  try {
    await assert.rejects(process.ready('http://127.0.0.1:1/status', {timeoutMs: 250}), error => {
      assert.match(error.message, /last probe: HTTP 503; process alive: true/);
      assert.doesNotMatch(error.message, /private-response|127\.0\.0\.1/);
      return true;
    });
    assert.ok(fetch.mock.callCount() > 0);
  } finally { await process.stop(); }
});

test('edge readiness uses OPTIONS and requires the exact expected status', async () => {
  let attempts = 0;
  await withProbe((request, response) => {
    assert.equal(request.method, 'OPTIONS');
    response.writeHead(++attempts < 2 ? 200 : 204); response.end();
  }, async (process, url) => {
    await process.ready(url, {timeoutMs: 2000, method: 'OPTIONS', expectedStatus: 204});
    assert.equal(attempts, 2, 'Other 2xx responses do not mark the Edge function ready');
  });
});

test('readiness bounds a stalled response body', async () => {
  await withProbe((_, response) => {
    response.writeHead(200); response.write('never finishes');
  }, async (process, url) => {
    const started = performance.now();
    await assert.rejects(process.ready(url, {timeoutMs: 250}), /did not become ready/);
    assert.ok(performance.now() - started < 2000);
  });
});

test('readiness detects an exited child', async () => {
  const process = localProcess(globalThis.process.execPath, ['-e', 'process.exit(2)'], {name: 'Exited fixture'});
  await process.done;
  await assert.rejects(process.ready('http://127.0.0.1:1/'), /Exited fixture exited/);
});

test('bucket startup retries only the explicit uninitialized response', async () => {
  let attempts = 0;
  const startup = Object.assign(new Error('Starting'), {
    name: 'XMinioServerNotInitialized', $metadata: {httpStatusCode: 503},
  });
  await initializeLocalBucket(async () => { if (++attempts < 2) throw startup; });
  assert.equal(attempts, 2);
  for (const error of [new Error('AccessDenied'), Object.assign(new Error('Other'), {$metadata: {httpStatusCode: 503}})]) {
    attempts = 0;
    await assert.rejects(initializeLocalBucket(async () => { attempts++; throw error; }), value => value === error);
    assert.equal(attempts, 1);
  }
});

test('bucket startup keeps a terminal initialization failure visible', async () => {
  const error = Object.assign(new Error('Starting'), {
    name: 'XMinioServerNotInitialized', $metadata: {httpStatusCode: 503},
  });
  const started = performance.now();
  await assert.rejects(initializeLocalBucket(async () => { throw error; }, {timeoutMs: 50}), value => value === error);
  assert.ok(performance.now() - started < 1000);
});


test('printed controls use the selected runtime with shell-safe quoting', () => {
  assert.equal(localControlInvocation("C:/family's tools/node.exe", 'win32'),
    "& 'C:/family''s tools/node.exe' scripts/local_backend.mjs");
  assert.equal(localControlInvocation("/family's tools/node", 'linux'),
    String.raw`'/family'\''s tools/node' scripts/local_backend.mjs`);
});

test('stop waits through a 503 until the local port can be reused', {timeout: 5000}, async () => {
  const saved = {runId: 'session', shutdownKey: 'test-only'};
  const draining = Promise.withResolvers();
  let accepted = false;
  const server = createServer((request, response) => {
    if (request.url === '/__local/stop') {
      assert.equal(request.headers.authorization, 'Bearer test-only');
      accepted = true;
      response.writeHead(202).end();
    } else {
      response.writeHead(accepted ? 503 : 200).end(JSON.stringify({ready: !accepted, runId: saved.runId}));
      if (accepted) draining.resolve();
    }
  });
  await listen(server);
  const port = server.address().port, origin = `http://127.0.0.1:${port}`;
  let finished = false;
  const stopping = stopLocalSession(origin, saved).then(() => { finished = true; });
  try {
    await draining.promise;
    assert.equal(finished, false);
  } finally {
    await closeServer(server);
    await stopping;
  }
  await stopLocalSession(origin, saved);
  const replacement = createServer();
  try { await listen(replacement, port); }
  finally { await closeServer(replacement); }
});

test('stop never sends its key to a replacement session or stops it during cleanup', async () => {
  let runId = 'original', posts = 0;
  const server = createServer((request, response) => {
    if (request.url === '/__local/stop') {
      posts++;
      runId = 'replacement';
      response.writeHead(202).end();
    } else {
      response.end(JSON.stringify({ready: true, runId}));
    }
  });
  await listen(server);
  const origin = `http://127.0.0.1:${server.address().port}`;
  try {
    const original = {runId, shutdownKey: 'test-only'};
    await stopLocalSession(origin, original);
    assert.equal(posts, 1);
    await assert.rejects(stopLocalSession(origin, original), /different session/);
    assert.equal(posts, 1);
  } finally { await closeServer(server); }
});

test('stop reports a deadline while the original listener remains open', async () => {
  const server = createServer((request, response) => {
    if (request.url === '/__local/stop') response.writeHead(202).end();
    else response.writeHead(503).end(JSON.stringify({ready: false, runId: 'closing'}));
  });
  await listen(server);
  try {
    await assert.rejects(stopLocalSession(`http://127.0.0.1:${server.address().port}`,
      {runId: 'closing', shutdownKey: 'test-only'}, {timeoutMs: 150}), /still in progress/);
  } finally { await closeServer(server); }
});

test('local daily maintenance expires inbox receipts and push registrations independently, without a push provider', async t => {
  const owner = '00000000-0000-4000-8000-000000000003';
  const {client, postgres} = await startTestDatabase({port: await freePort(), users: [{id: owner, email: 'parent@example.test'}]});
  t.after(async () => { await client.end(); await postgres.stop(); });
  const scalar = async (sql, args) => Object.values((await client.query(sql, args)).rows[0])[0];
  const family = await scalar("insert into public.families(name,owner_user_id) values('Trial',$1) returning id", [owner]);
  await client.query("insert into public.family_members values($1,$2,'admin')", [family, owner]);
  const child = await scalar("insert into public.children(family_id,nickname,grade) values($1,'Child',2) returning id", [family]);
  const reward = await scalar("insert into public.rewards(family_id,title,cost) values($1,'Trial reward',1) returning id", [family]);
  const {rows: events} = await client.query(`insert into public.redemptions(child_id,reward_id,frozen_amount,expires_at)
    select $1,$2,1,now()+interval '1 day' from generate_series(1,2) returning 'redemption:'||id as key`, [child, reward]);
  const keys = events.map(row => row.key);
  await client.query("select set_config('request.jwt.claims',$1,false)", [JSON.stringify({
    sub: owner, role: 'authenticated', session_id: 'local-retention', iat: Math.floor(Date.now() / 1000),
  })]);
  await client.query('set role authenticated');
  await client.query("select public.set_parent_pin($1,'1234')", [family]);
  await client.query("select public.verify_parent_pin($1,'1234')", [family]);
  await client.query("select public.ack_parent_notifications($1,$2,'read')", [family, JSON.stringify(keys)]);
  async function prepareDevices() {
    const prepared = await client.query(`select
      public.prepare_parent_push_device($1,gen_random_uuid(),repeat('a',48),1,gen_random_uuid())->>'device_id' as parent,
      public.prepare_task_push_device($2,gen_random_uuid(),repeat('b',48),1,gen_random_uuid())->>'device_id' as task`, [family, child]);
    return prepared.rows[0];
  }
  const old = await prepareDevices(), recent = await prepareDevices();
  await client.query('reset role');
  await client.query("update public.parent_notification_receipts set updated_at=now()-interval '91 days' where notification_key=$1", [keys[0]]);
  async function age(devices) {
    await client.query("update public.parent_push_devices set updated_at=now()-interval '91 days',prepared_until=now()-interval '90 days' where device_id=$1", [devices.parent]);
    await client.query("update public.task_push_devices set updated_at=now()-interval '91 days',prepared_until=now()-interval '90 days' where device_id=$1", [devices.task]);
  }
  await age(old);
  const survivors = async () => (await client.query(`select
    array(select notification_key from public.parent_notification_receipts order by notification_key) receipts,
    array(select device_id::text from public.parent_push_devices) parents,
    array(select device_id::text from public.task_push_devices) tasks`)).rows[0];
  const tick = localRetentionMaintenance(postgres);
  const day = new Date('2026-12-01T22:00:00Z');
  const failure = t.mock.method(console, 'error', () => {});
  await client.query('begin; lock table public.parent_notification_receipts in access exclusive mode');
  try { await tick(day); } finally { await client.query('rollback'); }
  assert.deepEqual(await survivors(), {receipts: [...keys].sort(), parents: [recent.parent], tasks: [recent.task]});
  assert.deepEqual(failure.mock.calls.map(call => call.arguments.at(-1)), ['55P03']);
  await age(recent);
  await tick(day);
  assert.deepEqual(await survivors(), {receipts: [keys[1]], parents: [recent.parent], tasks: [recent.task]});
  await tick(new Date('2026-12-02T00:00:00Z'));
  assert.deepEqual(await survivors(), {receipts: [keys[1]], parents: [], tasks: []});
});
