// Real loopback services for local app debugging.
import assert from 'node:assert/strict';
import {randomBytes, randomUUID} from 'node:crypto';
import {createServer} from 'node:http';
import {realpathSync} from 'node:fs';
import {pathToFileURL} from 'node:url';
import {parseArgs} from 'node:util';
import {setTimeout as delay} from 'node:timers/promises';
import {mkdir, readFile, writeFile} from 'node:fs/promises';
import {dirname, resolve, join} from 'node:path';
import {withAuthBackend} from './fixtures/auth_backend.mjs';
import {localSessionKeys, openLocalTrial} from './fixtures/local_trial.mjs';
import {createStorageBackend} from './fixtures/storage_backend.mjs';
import {startLocalEdge} from './fixtures/local_edge.mjs';
import {closeServer, forwardHttp, listen} from './fixtures/http_test_tools.mjs';

const directory=resolve('.dart_tool/local-backend'), controlPath=join(directory,'control.json');
const localPort=54321;
const aiPath='/functions/v1/ai-analysis';
const command=process.argv[2] ?? 'start';
const respond=(response,status,body)=>{
  response.writeHead(status,{'Content-Type':'application/json','Cache-Control':'no-store'});
  response.end(JSON.stringify(body));
};

export function parseLocalStartOptions(args) {
  const {values,tokens}=parseArgs({args,tokens:true,options:{
    'keep-data':{type:'boolean'},'trial-directory':{type:'string'},
  }});
  if (new Set(tokens.map(token=>token.name)).size!==tokens.length) throw new Error('Duplicate local start option');
  const keepData=values['keep-data']===true, trialDirectory=values['trial-directory'];
  if (trialDirectory!==undefined && (!keepData || !trialDirectory.trim())) {
    throw new Error('--trial-directory requires --keep-data and a directory path');
  }
  return {keepData,trialDirectory};
}

export async function startLocalBackend(keepData, port=localPort, trialDirectory) {
  assert.ok(Number.isInteger(port) && port > 0 && port <= 65535, 'Invalid local TCP port');
  if (trialDirectory!==undefined && (!keepData || typeof trialDirectory!=='string' || !trialDirectory.trim())) {
    throw new Error('A trial directory requires persistent mode and a directory path');
  }
  const trialRoot=resolve(trialDirectory ?? '.learning-planet-trial');
  const origin=`http://127.0.0.1:${port}`;
  const ai = takeLocalAiConfiguration(process.env);
  let finish, ready=false, config, backendPort;
  const done=new Promise(resolve=>{finish=resolve;});
  const runId=randomUUID(), shutdownKey=randomBytes(32).toString('hex'), edges=new Map();
  const gateway=createServer((request,response)=>{
    const path=new URL(request.url,origin).pathname;
    if(path==='/__local/health') {respond(response,ready?200:503,{ready,runId,temporary:!keepData});return;}
    if(path==='/__local/stop') {
      if(request.method!=='POST' || request.headers.authorization!==`Bearer ${shutdownKey}`) {
        respond(response,403,{error:'Local control authorization required'});return;
      }
      respond(response,202,{stopping:true});finish();return;
    }
    if(!ready) {respond(response,503,{error:'Local services are starting'});return;}
    const edge=edges.get(path);
    if(edge) {forwardHttp(request,response,edge.port,'/functions/v1');return;}
    if(path===aiPath) {respond(response,503,{error:'AI_UNAVAILABLE'});return;}
    if(['/auth/v1/','/rest/v1/','/storage/v1/'].some(prefix=>path.startsWith(prefix))) {
      forwardHttp(request,response,backendPort,'');return;
    }
    respond(response,404,{error:'This service is not configured in local debugging'});
  });
  // Reserve the known port before creating services or replacing a running session's configuration.
  await listen(gateway,port);
  const stop=()=>finish();
  process.once('SIGINT',stop);process.once('SIGTERM',stop);
  try {
    await mkdir(directory,{recursive:true});
    const trial = await openLocalTrial(trialRoot, directory, keepData, {explicitDirectory:trialDirectory!==undefined});
    const apiKeys = localSessionKeys(trial.credentials, keepData);
    await withAuthBackend(async (publicConfig,{database})=>{
      config=publicConfig;backendPort=Number(new URL(config.url).port);
      await database.client.query('grant service_role to http_authenticator');
      const service=apiKeys.service;
      const jobs=new Map();
      for (const name of ['run_task_maintenance','run_review_maintenance','run_reward_maintenance','run_child_export_maintenance']) {
        jobs.set(name, async () => {
          const client = database.postgres.getPgClient('postgres', {
            connectionTimeoutMillis: 5000, lock_timeout: 2000, statement_timeout: 30000,
          });
          try {
            await client.connect();
            await client.query(`select public.${name}()`);
          } finally { await client.end(); }
        });
      }
      for(const [path,kind] of [['worksheet-render','worksheet'],['permanent-cleanup','cleanup'],['account-deletion','account']]) {
        const worker=await startLocalEdge(kind,{url:config.url,anon:config.anon,service});
        jobs.set(path, async () => {
          const {status} = await worker.post(service,{mode:'drain'});
          // A worksheet claimed by another request between listing and claiming returns 200.
          if (kind === 'worksheet' && status === 200) return;
          assert.equal(status,202,'Local worker dispatch failed');
        });
        edges.set(`/functions/v1/${path}`,worker);
      }
      if(ai) edges.set(aiPath,await startLocalEdge('local-ai',{url:config.url,anon:config.anon,service,deepSeekKey:ai.key}));
      await configureLocalAiGateway(database.client,ai);
      jobs.set('retention', localRetentionMaintenance(database.postgres));
      await mkdir(directory,{recursive:true});
      await writeFile(join(directory,'defines.json'),JSON.stringify({APP_ENV:'development',LOCAL_BACKEND:true,
        SUPABASE_URL:origin,SUPABASE_ANON_KEY:config.anon},null,2)+'\n',{mode:0o600});
      await writeFile(controlPath,JSON.stringify({runId,url:origin,mailUrl:config.url,mailboxKey:config.mailboxKey,shutdownKey},null,2)+'\n',{mode:0o600});
      await trial.markReady?.();
      ready=true;
      const stopMaintenance=startLocalMaintenance(jobs);
      const cancelLifetime=scheduleLocalSessionEnd(apiKeys.expiresAt,()=>{
        console.log('Local session reached its expiration time.');finish();
      });
      console.log(`LOCAL_BACKEND_READY ${origin}`);
      console.log(keepData
        ? `Persistent local trial in ${trialRoot}. Use synthetic @example.test accounts. Restart with the same directory to reopen the family and files.`
        : 'Temporary empty database: use synthetic @example.test accounts only. Restarting starts a new database.');
      console.log('Public build configuration: .dart_tool/local-backend/defines.json');
      const cli = localControlInvocation();
      console.log(`Read OTP: ${cli} mail parent@example.test`);
      console.log(`Stop cleanly: ${cli} stop`);
      try {await done;} finally {
        ready=false;cancelLifetime();await stopMaintenance();
        for(const edge of edges.values())await edge.stop();edges.clear();
      }
    }, {
      createStorage: args => createStorageBackend({...args, apiKeys, minimumObjects: 0,
        persistentDirectory: trial.storage, requireExisting: trial.requireExisting}),
      persistentDirectory: trial.database, requireExisting: trial.requireExisting,
      trialRoot: trialDirectory===undefined ? undefined : dirname(trial.database),
      verifyTraffic: false, localCredentials: trial.credentials,
    });
  } finally {
    ready=false;
    for(const edge of edges.values())await edge.stop();
    await closeServer(gateway);
    process.removeListener('SIGINT',stop);process.removeListener('SIGTERM',stop);
  }
}

// Each queue has its own in-flight dispatch. A busy queue skips only its own next tick.
export function startLocalMaintenance(jobs) {
  const active = new Map();
  function tick() {
    for (const [name, run] of jobs) {
      if (active.has(name)) continue;
      const pending = Promise.resolve().then(run)
        .catch(error => console.error('Local maintenance failed:', name, error.code ?? error.name))
        .finally(() => active.delete(name));
      active.set(name, pending);
    }
  }
  tick();
  const timer = setInterval(tick, 60000);
  return async () => {
    clearInterval(timer);
    await Promise.all(active.values());
  };
}

export function takeLocalAiConfiguration(env) {
  const key = env.DEEPSEEK_API_KEY;
  // Child processes inherit the launcher environment unless explicitly overridden.
  // Only the local-ai Edge gets its selected key back.
  delete env.DEEPSEEK_API_KEY;
  delete env.OPENAI_API_KEY;
  if (!env.LOCAL_AI_PROVIDER) return null;
  if (env.LOCAL_AI_PROVIDER !== 'deepseek') throw new Error('LOCAL_AI_PROVIDER must be deepseek');
  const model = env.LOCAL_AI_MODEL;
  if (!model || !/^[\x21-\x7e]+$/.test(model)) throw new Error('Set LOCAL_AI_MODEL to a model ID');
  const reserve = env.LOCAL_AI_RESERVE_CENTS;
  if (!/^[1-9]\d{0,4}$/.test(reserve ?? '') || Number(reserve) > 30000) {
    throw new Error('Set LOCAL_AI_RESERVE_CENTS to an integer between 1 and 30000');
  }
  if (!key || !/^[A-Za-z0-9._~+/=-]+$/.test(key)) throw new Error('Set DEEPSEEK_API_KEY for the local AI service');
  return {provider: 'deepseek', model, reserveCents: Number(reserve), key};
}

export async function configureLocalAiGateway(client, ai) {
  if (ai) {
    await client.query(`update public.ai_gateway_config set enabled=true, provider=$1, model=$2, reserve_cents=$3 where singleton`,
      [ai.provider, ai.model, ai.reserveCents]);
  } else {
    await client.query('update public.ai_gateway_config set enabled=false, provider=default, model=default, reserve_cents=default where singleton');
  }
}

export function localRetentionMaintenance(postgres) {
  const daily = [
    ['Local retention maintenance failed:', 'select public.purge_runtime_diagnostics(), public.purge_configuration_intervals()'],
    ['Local inbox retention failed:', 'select public.purge_parent_notification_receipts()'],
    ['Local parent push retention failed:', 'select public.purge_parent_push()'],
    ['Local task push retention failed:', 'select public.purge_task_push()'],
  ];
  const completedDays = new Map();
  let running;
  async function purge(sql) {
    const client = postgres.getPgClient('postgres', {
      connectionTimeoutMillis: 5000, lock_timeout: 2000, statement_timeout: 15000,
    });
    try {
      await client.connect();
      await client.query(sql);
    } finally { await client.end(); }
  }
  return function runRetention(now = new Date()) {
    const utcDay = now.toISOString().slice(0, 10);
    if (running) return running;
    // AI output can expire any minute. Daily groups use separate connections so their waits do not add up at shutdown.
    const pending = [purge('select public.purge_expired_ai_output()')
      .catch(error => console.error('Local AI retention maintenance failed:', error.code ?? error.name))];
    for (const [failure, sql] of daily) {
      if (completedDays.get(sql) === utcDay) continue;
      pending.push(purge(sql).then(() => completedDays.set(sql, utcDay))
        .catch(error => console.error(failure, error.code ?? error.name)));
    }
    running = Promise.all(pending).finally(() => { running = undefined; });
    return running;
  };
}

export function scheduleLocalSessionEnd(expiresAt, finish) {
  let timer;
  function schedule() {
    const remainingMs = expiresAt * 1000 - Date.now();
    if (remainingMs <= 0) { finish(); return; }
    // Node converts a delay greater than 2^31-1 ms to 1 ms. Recheck the absolute deadline between chunks.
    timer = setTimeout(schedule, Math.min(remainingMs, 0x7fffffff));
  }
  schedule();
  return () => clearTimeout(timer);
}

// The runtime selected by the launcher may differ from the shell's default Node.
export function localControlInvocation(binary = process.execPath, platform = process.platform) {
  const quoted = platform === 'win32'
    ? "& '" + binary.replaceAll("'", "''") + "'"
    : "'" + binary.replaceAll("'", "'\\''") + "'";
  return `${quoted} scripts/local_backend.mjs`;
}

async function localHealth(origin, timeoutMs) {
  const response = await fetch(`${origin}/__local/health`, {signal: AbortSignal.timeout(timeoutMs)});
  const status = await response.json();
  assert.equal(typeof status.runId, 'string', 'Unrecognized local service');
  return status;
}

export async function stopLocalSession(origin, saved, {timeoutMs = 60000} = {}) {
  try {
    const status = await localHealth(origin, 3000);
    assert.equal(status.runId, saved.runId, 'Local control belongs to a different session');
    const response = await fetch(`${origin}/__local/stop`, {
      method: 'POST', headers: {Authorization: `Bearer ${saved.shutdownKey}`}, signal: AbortSignal.timeout(3000),
    });
    await response.arrayBuffer();
    assert.equal(response.status, 202, 'Local shutdown request was refused');
  } catch (error) {
    if (error.cause?.code === 'ECONNREFUSED') return;
    throw error;
  }

  // The public listener closes last, after Storage, Auth, the workers and PostgreSQL.
  const deadline = performance.now() + timeoutMs;
  while (performance.now() < deadline) {
    const remaining = Math.max(1, Math.ceil(deadline - performance.now()));
    try {
      const status = await localHealth(origin, Math.min(remaining, 1000));
      if (status.runId !== saved.runId) return;
    } catch (error) {
      if (error.cause?.code === 'ECONNREFUSED') return;
      // The final HTTP probe can be interrupted as the listener closes.
      if (!['UND_ERR_SOCKET', 'ECONNRESET'].includes(error.cause?.code) && error.name !== 'TimeoutError') throw error;
    }
    await delay(Math.min(150, Math.max(0, deadline - performance.now())));
  }
  throw new Error('Local shutdown is still in progress. Check the service terminal and run stop again.');
}

async function control() {
  const origin=`http://127.0.0.1:${localPort}`;
  const saved=JSON.parse(await readFile(controlPath,'utf8'));
  assert.equal(saved.url,origin,'Only this local origin is supported');
  if(command==='stop') {
    await stopLocalSession(origin, saved);
    console.log('Local services stopped.');return;
  }
  const status=await localHealth(origin, 3000);
  assert.equal(status.runId,saved.runId,'Local control belongs to a different session');
  assert.equal(status.ready,true,'Local session is not ready');
  if(command==='status') {
    console.log(status.temporary === false
      ? 'Local services ready; persistent trial data; loopback only.'
      : 'Local services ready; temporary database; loopback only.');
    return;
  }
  const email=(process.argv[3]??'').trim().toLowerCase();
  assert.match(email,/^[a-z0-9._+-]+@example\.test$/,'Use a synthetic @example.test address');
  const mailOrigin=new URL(saved.mailUrl);
  assert.equal(mailOrigin.protocol,'http:');assert.equal(mailOrigin.hostname,'127.0.0.1');
  const mail=await fetch(`${saved.mailUrl}/__test/mail?email=${encodeURIComponent(email)}`,
    {headers:{'x-test-mailbox-key':saved.mailboxKey},signal:AbortSignal.timeout(3000)});
  if(mail.status===404) {console.log('No local message for this account yet.');return;}
  assert.equal(mail.status,200);const message=await mail.json();assert.match(message.code,/^\d{8}$/);
  console.log(`Local OTP for ${email}: ${message.code}`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  if (command === 'start') {
    const {keepData,trialDirectory} = parseLocalStartOptions(process.argv.slice(3));
    await startLocalBackend(keepData,localPort,trialDirectory);
  } else if (['mail','status','stop'].includes(command)) {
    if (process.argv.length!==(command==='mail'?4:3)) throw new Error('Usage: status | stop | mail <email>');
    await control();
  } else {
    throw new Error('Usage: local_backend.mjs start [--keep-data [--trial-directory <path>]] | status | stop | mail <email>');
  }
}
