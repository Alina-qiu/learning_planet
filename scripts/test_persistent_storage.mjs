import assert from 'node:assert/strict';
import {createHash, randomBytes, randomUUID} from 'node:crypto';
import {cp, mkdtemp, mkdir, readFile, readdir, realpath, rename, rm, symlink, writeFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {basename, join, resolve} from 'node:path';
import {test} from 'node:test';
import {createStorageBackend, waitForStorage} from './fixtures/storage_backend.mjs';
import {freePort, isolatedEnv, localProcess} from './fixtures/http_test_tools.mjs';
import {realApiClient} from './fixtures/real_api_client.mjs';
import {stopLocalSession} from './local_backend.mjs';
import {verifyTrialCopy} from './verify_trial_copy.mjs';

test('a slow Storage launch gets one progress notice and can become ready without restarting', async t => {
  t.mock.timers.enable({apis: ['setTimeout']});
  const messages = [];
  let probesStarted = 0;
  const storage = {ready(url, options) {
    probesStarted++;
    assert.equal(url, 'http://127.0.0.1:51000/status');
    assert.equal(options.expectedStatus, 200);
    return new Promise((resolve, reject) => {
      const deadline = setTimeout(() => reject(new Error('readiness timed out')), options.timeoutMs);
      setTimeout(() => { clearTimeout(deadline); resolve({elapsedMs: 65_000}); }, 65_000);
    });
  }};
  const result = waitForStorage(storage, 51000, message => messages.push(message));
  t.mock.timers.tick(59_999);
  assert.deepEqual(messages, []);
  t.mock.timers.tick(1);
  assert.equal(messages.length, 1);
  t.mock.timers.tick(5_000);
  assert.deepEqual(await result, {elapsedMs: 65_000});
  assert.equal(probesStarted, 1);
  t.mock.timers.tick(120_000);
  assert.equal(messages.length, 1);
});

test('an early Storage exit is returned immediately and cancels its progress notice', async t => {
  t.mock.timers.enable({apis: ['setTimeout']});
  const messages = [], failure = new Error('Storage exited');
  const storage = {ready: async () => { throw failure; }};
  await assert.rejects(waitForStorage(storage, 51000, message => messages.push(message)), error => error === failure);
  t.mock.timers.tick(120_000);
  assert.deepEqual(messages, []);
});

test('persistent MinIO reopens the original private objects and refuses a missing or incompatible volume', async () => {
  const root = await mkdtemp(join(tmpdir(), 'learning-planet-storage-restart-'));
  const persistentDirectory = join(root, 'storage'), fixture = join(root, 'backup');
  const secret = randomBytes(32).toString('hex');
  const settings = {secret, persistentDirectory, minimumObjects: 0};
  const reopen = () => createStorageBackend({...settings, requireExisting: true});
  const key = 'tenant/wrong-question-images/child/image.png', bytes = Buffer.from('private restart fixture');
  const hash = value => createHash('sha256').update(value).digest('hex');
  const file = hash(key) + '.bin';
  let backend;
  try {
    await assert.rejects(reopen(), /Missing local storage manifest/);
    await mkdir(fixture);
    await writeFile(join(fixture, file), bytes);
    await writeFile(join(fixture, 'manifest.json'), JSON.stringify({version: 1, objects: [
      {key, file, size: bytes.length, sha256: hash(bytes), attributes: {ContentType: 'image/png'}},
    ]}));
    backend = await createStorageBackend(settings);
    await backend.restoreObjects(fixture);
    await assert.rejects(reopen(), {code: 'EADDRINUSE'});
    await backend.stop(); backend = null;
    const manifest = join(persistentDirectory, 'storage.json'), data = join(persistentDirectory, 'objects');
    assert.deepEqual((await readdir(persistentDirectory)).sort(), ['objects', 'storage.json']);
    assert.ok(!(await readdir(data)).includes('migrations'));
    const original = await readFile(manifest, 'utf8');
    assert.ok(!original.includes(secret));
    await assert.rejects(createStorageBackend({...settings, secret: secret + 'wrong', requireExisting: true}), /credentials/);
    await writeFile(manifest, JSON.stringify({...JSON.parse(original), volumeId: 'different'}));
    await assert.rejects(reopen(), /volume identity changed/);
    await writeFile(manifest, original);
    await rename(data, join(root, 'disconnected'));
    await assert.rejects(reopen(), {code: 'ENOENT'});
    assert.ok(!(await readdir(persistentDirectory)).includes('objects'));
    await rename(join(root, 'disconnected'), data);
    const bucket = join(data, 'learning-planet-integration');
    await rename(bucket, join(root, 'removed-bucket'));
    await assert.rejects(reopen(), /bucket is missing/);
    assert.ok(!(await readdir(data)).includes('learning-planet-integration'));
    await rename(join(root, 'removed-bucket'), bucket);
    backend = await reopen();
    assert.deepEqual(await backend.inspectObjects(), [{key, size: bytes.length, sha256: hash(bytes)}]);
    const after = join(root, 'after');
    await backend.backupObjects(after);
    assert.deepEqual(await readFile(join(after, file)), bytes);
    assert.equal(JSON.parse(await readFile(join(after, 'manifest.json'), 'utf8')).objects[0].attributes.ContentType, 'image/png');
  } finally {
    await backend?.stop();
    await rm(root, {recursive: true, force: true});
  }
});

test('a stopped family trial reopens at a different path with its session, private images and original ledger', async t => {
  const temporary = await mkdtemp(join(await realpath(tmpdir()), 'learning-planet-cold-restore-'));
  const source = join(temporary, 'original home'), target = join(temporary, '恢复 home');
  const external = join(temporary,'独立 volume'), prepared = new Set();
  const trial = '.learning-planet-trial', generated = '.dart_tool/local-backend';
  const port = await freePort(), url = `http://127.0.0.1:${port}`;
  const readJson = async path => JSON.parse(await readFile(path, 'utf8'));
  let service, control;
  async function start(project, trialDirectory) {
    if (!prepared.has(project)) {
      await mkdir(project, {recursive: true});
      for (const name of ['scripts/local_backend.mjs', 'scripts/fixtures', 'supabase/config.toml',
        'supabase/templates', 'supabase/functions', 'supabase/migrations']) {
        await cp(resolve(name), join(project, name), {recursive: true});
      }
      await symlink(resolve('node_modules'), join(project, 'node_modules'), 'junction');
      prepared.add(project);
    }
    const env = isolatedEnv(['DEEPSEEK_', 'OPENAI_', 'LOCAL_AI_', 'SUPABASE_']);
    const entry = `import {startLocalBackend,parseLocalStartOptions} from './scripts/local_backend.mjs';
      const {keepData,trialDirectory}=parseLocalStartOptions(process.argv.slice(2)); await startLocalBackend(keepData,${port},trialDirectory)`;
    const fixture=join(project,'trial-start.mjs');
    await writeFile(fixture,entry);
    const args = [fixture,'--keep-data'];
    if (trialDirectory) args.push('--trial-directory',trialDirectory);
    service = localProcess(process.execPath, args, {env, cwd: project, name: 'Persistent family trial'});
    await service.ready(url + '/__local/health', {timeoutMs: 240000, expectedStatus: 200});
    control = await readJson(join(project, generated, 'control.json'));
    const health = await (await fetch(url + '/__local/health')).json();
    assert.deepEqual(health, {ready: true, runId: control.runId, temporary: false});
    const defines = await readJson(join(project, generated, 'defines.json'));
    assert.equal(defines.SUPABASE_URL, url);
    return {anon: defines.SUPABASE_ANON_KEY, ...realApiClient({url, anon: defines.SUPABASE_ANON_KEY})};
  }
  async function stop() {
    await stopLocalSession(url, control);
    await service.successful();
    service = control = null;
  }
  try {
    let client = await start(source,external);
    const originalAnon = client.anon;
    // This private endpoint provides only the synthetic OTP mailbox and test login.
    const mailbox = realApiClient({url: control.mailUrl, anon: originalAnon, mailboxKey: control.mailboxKey});
    const owner = await mailbox.account(), outsider = await mailbox.account();
    const family = await client.family(owner);
    await client.family(outsider);
    let token = owner.token;
    const child = {target_child_id: family.child};
    const rpc = (name, args) => client.rpc(name, token, args);
    assert.equal((await rpc('read_ai_settings', {target_family_id: family.id})).available, false);
    const bytes = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=', 'base64');
    const draft = randomUUID();
    const media = await rpc('begin_question_media_upload', {...child, draft_id: draft,
      payload_hash: createHash('sha256').update(bytes).digest('hex')});
    const bucket = '/storage/v1/object', paths = [media.original_path, media.processed_path];
    for (const path of paths) {
      const upload = await client.api(`${bucket}/wrong-question-images/${path}`, token, {method: 'POST', body: bytes, type: 'image/png'});
      assert.equal(upload.status, 200);
    }
    await rpc('record_question_ocr', {target_draft_id: draft, result: {text: '2+2=?'}});
    const question = await rpc('save_review_question', {...child, config: {
      kind: 'question', subject: 'math', prompt: '2+2=?', answers: ['4'], ocr_confirmed: true, ocr_draft_id: draft}});
    const today = await rpc('family_today', child);
    await rpc('save_task_schedule', {...child, config: {title: '家庭迁移演练', recurrence: 'once',
      starts_on: today, ends_on: today, start_time: '00:00', due_time: '23:59', minimum_seconds: 0, coins: 15, xp: 20}});
    const tasks = await client.api(`/rest/v1/task_instances?child_id=eq.${family.child}&title=eq.${encodeURIComponent('家庭迁移演练')}&select=id`, token);
    assert.equal(tasks.status, 200); assert.equal(tasks.data.length, 1);
    const task = tasks.data[0].id;
    const command = {target_task_id: task, completion_key: `task:${task}:${randomUUID()}`, parent_reason: '迁移回归补签'};
    await rpc('complete_task', command);
    async function rows(table, filter, auth = token) {
      const response = await client.api(`/rest/v1/${table}?${filter}&order=id`, auth);
      assert.equal(response.status, 200);
      return response.data;
    }
    const ledgerQuery = `child_id=eq.${family.child}`;
    const before = await rows('ledger_entries', ledgerQuery);
    assert.equal(before.length, 2);
    const wallet = await rpc('wallet_overview', child);
    const firstRun = control.runId;
    await stop();
    assert.equal((await readJson(join(external,'profile.json'))).ready,true);
    assert.ok((await readdir(join(external,'storage','objects'))).includes('learning-planet-integration'));
    assert.ok((await readdir(join(external,'database','data'))).includes('PG_VERSION'));
    await assert.rejects(readdir(join(source,trial)),{code:'ENOENT'});
    client = await start(source,external);
    assert.notEqual(control.runId,firstRun);
    assert.equal(client.anon,originalAnon);
    const signed = await client.api(`${bucket}/sign/wrong-question-images/${paths[0]}`,token,{method:'POST',body:{expiresIn:60}});
    assert.equal(signed.status,200);
    const reopenedImage=await fetch(url+'/storage/v1'+signed.data.signedURL);
    assert.equal(reopenedImage.status,200); assert.deepEqual(Buffer.from(await reopenedImage.arrayBuffer()),bytes);
    await stop();
    t.diagnostic(`External trial at ${external}: private image (${bytes.length} bytes) downloaded identically after stop and restart. Original project default was absent.`);
    await mkdir(target);
    await cp(external, join(target, trial), {recursive: true, verbatimSymlinks: true});
    const copied = join(target, trial);
    const objectDir = join(copied, 'storage/objects/learning-planet-integration');
    const objectName = (await readdir(objectDir, {recursive: true})).find(name => basename(name) === 'xl.meta');
    assert.ok(objectName, 'The restored copy must contain a physical MinIO object');
    const file = join(objectDir, objectName), contents = await readFile(file);
    assert.ok(contents.length > 0);
    const damaged = Buffer.from(contents);
    damaged[damaged.length - 1] ^= 1;
    await writeFile(file, damaged);
    await assert.rejects(verifyTrialCopy(external, copied), /副本文件内容不同/);
    await rename(file, join(temporary, 'missing-object'));
    await assert.rejects(verifyTrialCopy(external, copied), /副本缺少条目/);
    await writeFile(file, contents);
    const checkedFiles = await verifyTrialCopy(external, copied);
    assert.ok(checkedFiles > 0);
    t.diagnostic(`Verified ${checkedFiles} files in the stopped family copy, including hidden entries; rejected one missing object file and same-length corruption before reopening.`);
    // A working copy must not depend on the old data or generated credentials.
    await rename(source, join(temporary, 'disconnected original'));
    await rename(external,join(temporary,'disconnected volume'));
    await assert.rejects(readFile(join(target, generated, 'credentials.json')), {code: 'ENOENT'});
    client = await start(target);
    assert.notEqual(control.runId, firstRun);
    assert.equal(client.anon, originalAnon, 'Existing APK must still recognize the restored service');
    const user = await client.api('/auth/v1/user', token);
    assert.equal(user.status, 200); assert.equal(user.data.id, owner.id);
    const refresh = await client.api('/auth/v1/token?grant_type=refresh_token', client.anon,
      {method: 'POST', body: {refresh_token: owner.session.refresh_token}});
    assert.equal(refresh.status, 200); assert.equal(refresh.data.user.id, owner.id);
    token = refresh.data.access_token;
    assert.equal((await rpc('verify_parent_pin', {target_family_id: family.id, candidate_pin: '2468'}))[0].verified, true);
    const readQuestion = await rows('wrong_questions', `id=eq.${question}`);
    assert.equal(readQuestion.length, 1); assert.equal(readQuestion[0].final_text, '2+2=?');
    assert.equal(readQuestion[0].subject, 'math');
    assert.deepEqual(await rows('wrong_questions', `id=eq.${question}`, outsider.token), []);
    assert.deepEqual(await rows('ledger_entries', ledgerQuery, outsider.token), []);
    for (const path of paths) {
      const sign = auth => client.api(`${bucket}/sign/wrong-question-images/${path}`, auth,
        {method: 'POST', body: {expiresIn: 60}});
      const signed = await sign(token);
      assert.equal(signed.status, 200);
      const image = await fetch(url + '/storage/v1' + signed.data.signedURL);
      assert.equal(image.status, 200); assert.deepEqual(Buffer.from(await image.arrayBuffer()), bytes);
      for (const other of [outsider.token, client.anon]) {
        assert.ok([400, 401, 403, 404].includes((await sign(other)).status));
      }
    }
    assert.equal((await rows('task_instances', `id=eq.${task}`))[0].status, 'completed');
    assert.deepEqual(await rows('ledger_entries', ledgerQuery), before);
    assert.deepEqual(await rpc('wallet_overview', child), wallet);
    await rpc('complete_task', command);
    assert.deepEqual(await rows('ledger_entries', ledgerQuery), before);
    assert.deepEqual(await rpc('wallet_overview', child), wallet);
    t.diagnostic('Copied only the stopped profile; both image bodies, original session and refreshed token, parent PIN, cross-family restrictions, and two unchanged ledger entries verified.');
  } finally {
    try {
      if (control) await stop();
      else if (service) await service.stop();
    } finally { await rm(temporary, {recursive: true, force: true}); }
  }
});
