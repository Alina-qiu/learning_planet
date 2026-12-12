// Exercise the mobile API contracts against real Auth, PostgREST, PostgreSQL and Deno.
// The provider response is synthetic. The Deno process can only connect to loopback.
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {createServer} from 'node:http';
import {resolve} from 'node:path';
import {setTimeout as delay} from 'node:timers/promises';
import {withAuthBackend} from './fixtures/auth_backend.mjs';
import {realApiClient} from './fixtures/real_api_client.mjs';
import {closeServer, forwardHttp, freePort, isolatedEnv, listen, localProcess, signedJwt} from './fixtures/http_test_tools.mjs';

const responses = {
  question_analysis: {subject:{value:'english',confidence:.96}, knowledge_points: ['名词复数'], difficulty: 'easy',
    error_reasons: ['unknown'], confidence: .8, safety_flags: []},
  similar_question: {prompt: '4 + 5 = ?', answers: ['9'], explanation: '4 加 5 等于 9。', knowledge_point: '加法', difficulty: 'easy', confidence: 0.9, safety_flags: []},
  weekly_report: {summaries: [{text: '可以一起查看本周的任务记录。', evidence_ids: ['tasks']}],
    recommendation: {text: '先从一道复习题开始。', evidence_ids: ['due_now']}, confidence: 0.8, safety_flags: []},
};

await withAuthBackend(async (config, {database, secret}) => {
  const {account, family, rpc} = realApiClient(config);
  const parent = await account();
  const home = await family(parent);
  const outsider = await account();
  const otherHome = await family(outsider);
  const sql = database.client;
  await sql.query('grant service_role to http_authenticator');
  // Four simulated reservations exactly fill the test family's one-yuan budget.
  const reserveCents = 25;
  await sql.query("update public.ai_gateway_config set enabled=true, provider='deepseek', model='deepseek-flash', reserve_cents=$1", [reserveCents]);

  const hits = [];
  const filteredInput = {subject:'math', text:'Compute 2 + 4.'};
  const providerRequestId = randomUUID();
  const modelProxy = createServer(async (req, res) => {
    if (req.url !== '/deepseek-provider') {
      forwardHttp(req, res, Number(new URL(config.url).port), '');
      return;
    }
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const request = JSON.parse(Buffer.concat(chunks).toString());
    const name = request.text.format.name;
    const input = JSON.parse(request.input);
    hits.push({name, input, model: request.model, auth: req.headers.authorization});
    if (name === 'question_analysis' && input.text === filteredInput.text) {
      res.writeHead(400, {'Content-Type': 'application/json'});
      res.end(JSON.stringify({error: {type:'invalid_request_error',
        message:`Content Exists Risk (request_id: ${providerRequestId})`}}));
      return;
    }
    res.writeHead(200, {'Content-Type': 'application/json'});
    res.end(JSON.stringify({status: 'completed', output: [{type: 'message', content: [
      {type: 'output_text', text: JSON.stringify(responses[name])},
    ]}]}));
  });
  let edge;
  try {
    await listen(modelProxy);
    const proxyPort = modelProxy.address().port;
    const edgePort = await freePort();
    const url = `http://127.0.0.1:${edgePort}/functions/v1/ai-analysis`;
    const env = isolatedEnv(['SUPABASE_', 'TEST_EDGE_', 'DEEPSEEK_', 'OPENAI_', 'LOCAL_AI_']);
    const envNames = {SUPABASE_URL: `http://127.0.0.1:${proxyPort}`, SUPABASE_ANON_KEY: config.anon,
      SUPABASE_SERVICE_ROLE_KEY: signedJwt(secret, {role:'service_role'}), TEST_EDGE_KIND: 'ai',
      TEST_EDGE_PORT: String(edgePort), DEEPSEEK_API_KEY: 'local-test-only'};
    const deno = resolve(process.platform === 'win32' ? 'node_modules/deno/deno.exe' : 'node_modules/.bin/deno');
    edge = localProcess(deno, ['run', '--cached-only', '--config', 'supabase/functions/worksheet-render/deno.json',
      '--allow-env='+[...Object.keys(envNames), 'OPENAI_API_KEY'].join(','),
      `--allow-net=127.0.0.1:${proxyPort},127.0.0.1:${edgePort}`, '--allow-read='+resolve('supabase/functions'),
      'scripts/fixtures/edge_bootstrap.mjs'], {env: {...env, ...envNames}, name: 'Local AI integration'});
    await edge.ready(url, {method: 'OPTIONS', expectedStatus: 204, timeoutMs: 60000});
    async function submit(body, token = parent.token) {
      const res = await fetch(url, {method: 'POST', headers: {apikey: config.anon, Authorization: 'Bearer '+token,
        'Content-Type': 'application/json'}, body: JSON.stringify(body), signal: AbortSignal.timeout(10000)});
      return {status: res.status, data: await res.json()};
    }
    const settingsArgs = {target_family_id: home.id};
    const settings = () => rpc('read_ai_settings', parent.token, settingsArgs);
    const initial = await settings();
    const {generation} = await rpc('read_ai_context', parent.token, {target_child_id: home.child});
    const text = '2 + 3 = ?';
    const analysis = {subject: 'math', text:'Write the plural of mouse.'};
    const body = input => ({request_id: randomUUID(), child_id: home.child, consent: true, generation, input});
    async function receiptFor(request) {
      const inspect = () => rpc('resolve_ai_analysis', parent.token, {target_child_id:home.child,
        request_id:request.request_id, input:request.input, expected_generation:generation, operation:'inspect'});
      let receipt = await inspect();
      const deadline = Date.now() + 15000;
      while (receipt.status === 'running' && Date.now() < deadline) {
        await delay(50);
        receipt = await inspect();
      }
      return receipt;
    }
    assert.equal(initial.enabled, false);
    assert.equal((await submit(body(analysis))).status, 403);
    await rpc('update_ai_settings', parent.token, {...settingsArgs, expected_version: initial.version,
      settings: {enabled: true, monthly_limit: 3, budget_cents: 100, retention_days: 1}});
    assert.equal((await submit(body(analysis), outsider.token)).status, 403);
    assert.equal((await submit({...body(analysis), consent:false})).status, 400);
    assert.equal(hits.length, 0);

    const reportContext = () => rpc('weekly_report_ai_context', parent.token, {target_child_id:home.child, anchor_date:'2026-03-08'});
    const {input: previousWeek} = await reportContext();
    const sourceConfig = {kind:'question', subject:'math', prompt:text, answers:['4'], ocr_confirmed:true};
    const qid = await rpc('save_review_question', parent.token, {target_child_id:home.child, config:sourceConfig});
    const sourceVersion = async () => Number((await sql.query('select content_version from public.wrong_questions where id=$1',[qid])).rows[0].content_version);
    const previousSource = {subject:'math', text, kind:'similar', source_question_id:qid, source_version:await sourceVersion(), knowledge_point:'加法', difficulty:'easy'};
    await rpc('save_review_question', parent.token, {target_child_id:home.child, target_question_id:qid,
      config:{...sourceConfig, answers:['5'], expected_version:previousSource.source_version}});
    const similar = {...previousSource, source_version:await sourceVersion()};
    assert.ok(similar.source_version > previousSource.source_version);
    const questionConfig = {kind:'question',subject:analysis.subject,prompt:analysis.text,answers:['mice'],ocr_confirmed:true};
    const question = await rpc('save_review_question',parent.token,{target_child_id:home.child,config:questionConfig});
    const matching = async subject => {
      const page = await rpc('question_catalog_page',parent.token,{target_child_id:home.child,
        filters:{kind:'question',subject,archive:'active',mastery:'all',keyword:analysis.text}});
      return page.items.filter(row => row.id === question);
    };
    const {input: weekly} = await reportContext();
    assert.ok(weekly.snapshot.due_now > previousWeek.snapshot.due_now);
    const quota = await settings();
    assert.ok(quota.requests < quota.monthly_limit && quota.reserved_cents + reserveCents <= quota.budget_cents);
    for (const [input, error] of [[previousSource, 'AI_SOURCE_CHANGED'], [previousWeek, 'AI_REPORT_CHANGED']]) {
      const request = body(input);
      assert.deepEqual(await submit(request), {status:403, data:{error}});
      assert.equal((await receiptFor(request)).status, 'unknown');
      const after = await settings();
      assert.equal(after.requests, quota.requests);
      assert.equal(after.reserved_cents, quota.reserved_cents);
      assert.equal(hits.length, 0);
    }
    console.log('PASS stale similar source and weekly snapshot: definite rejections, no receipt, no monthly usage, no budget reservation and no provider calls.');
    for (const [name,input] of [['question_analysis',analysis], ['similar_question',similar], ['weekly_report',weekly]]) {
      const request = body(input);
      assert.equal((await submit(request)).status, 202, name);
      const receipt = await receiptFor(request);
      assert.equal(receipt.status, 'completed', name);
      assert.equal(receipt.result.model_version, 'deepseek-flash');
      assert.deepEqual(receipt.result.safety_flags, []);
      if (input === analysis) {
        const suggestion = receipt.result.structured_output;
        assert.equal(receipt.result.prompt_version,'question-structure-v2');
        assert.deepEqual(suggestion.subject,responses.question_analysis.subject);
        assert.deepEqual(suggestion.knowledge_points,['名词复数']);
        const [unchanged] = await matching('math');
        assert.ok(unchanged);
        assert.deepEqual(await matching('english'),[]);
        await rpc('save_review_question',parent.token,{target_child_id:home.child,target_question_id:question,
          config:{...questionConfig,subject:suggestion.subject.value,expected_version:unchanged.content_version}});
        assert.deepEqual(await matching('math'),[]);
        assert.equal((await matching('english'))[0].id,question);
      }
      if (input === similar) assert.deepEqual(receipt.result.structured_output.answers, ['9']);
      if (input === weekly) assert.deepEqual(receipt.result.evidence, weekly);
      assert.equal((await submit(request)).data.status, 'completed');
    }
    assert.deepEqual(hits.map(h => h.name), Object.keys(responses));
    assert.ok(hits.every(h => h.auth === 'Bearer local-test-only' && h.model === 'deepseek-flash'));
    assert.deepEqual(hits[0].input, {grade: 2, ...analysis});
    assert.deepEqual(hits[1].input, {grade:2, subject:'math', text, knowledge_point:similar.knowledge_point, difficulty:similar.difficulty});
    assert.deepEqual(hits[2].input, weekly.snapshot);
    const limited = await submit(body(analysis));
    assert.equal(limited.status, 403);
    assert.equal(limited.data.error, 'AI_LIMIT_REACHED');
    const used = await settings();
    assert.equal(used.requests, 3);
    assert.equal(used.reserved_cents, 3 * reserveCents);
    assert.equal(hits.length, 3);
    await rpc('update_ai_settings', parent.token, {...settingsArgs, expected_version:used.version,
      settings:{enabled:true, monthly_limit:5, budget_cents:100, retention_days:1}});
    const filteredRequest = body(filteredInput);
    assert.equal((await submit(filteredRequest)).status, 202);
    const filteredReceipt = await receiptFor(filteredRequest);
    assert.equal(filteredReceipt.status, 'completed');
    assert.deepEqual(filteredReceipt.result, {model_version:'deepseek-flash', prompt_version:'question-structure-v2',
      safety_flags:['refused'], raw_output:'', confidence:0,
      structured_output:{subject:null, knowledge_points:[], difficulty:'unknown', error_reasons:[]}});
    assert.ok(!JSON.stringify(filteredReceipt).includes(providerRequestId));
    assert.ok(!JSON.stringify(filteredReceipt).includes(filteredInput.text));
    assert.deepEqual(hits[3], {name:'question_analysis', input:{grade:2, ...filteredInput},
      model:'deepseek-flash', auth:'Bearer local-test-only'});
    const replay = await submit(filteredRequest);
    assert.equal(replay.status, 200);
    assert.deepEqual(replay.data, filteredReceipt);
    assert.equal((await submit(filteredRequest, outsider.token)).status, 403);
    const exhausted = await submit(body(analysis));
    assert.equal(exhausted.status, 403);
    assert.equal(exhausted.data.error, 'AI_LIMIT_REACHED');
    assert.equal(hits.length, 4);
    const afterRefusal = await settings();
    assert.equal(afterRefusal.requests, 4);
    assert.equal(afterRefusal.monthly_limit, 5);
    assert.equal(afterRefusal.reserved_cents, 4 * reserveCents);
    assert.equal(afterRefusal.budget_cents, afterRefusal.reserved_cents);
    const otherContext = await rpc('read_ai_context', outsider.token, {target_child_id:otherHome.child});
    const otherRequest = {...body(analysis), child_id:otherHome.child, generation:otherContext.generation};
    assert.deepEqual(await submit(otherRequest, outsider.token), {status:403, data:{error:'AI_DISABLED'}});
    assert.equal(hits.length, 4);
    const otherSettings = await rpc('read_ai_settings', outsider.token, {target_family_id:otherHome.id});
    assert.equal(otherSettings.enabled, false);
    assert.equal(otherSettings.requests, 0);
    assert.equal(otherSettings.reserved_cents, 0);
    console.log('PASS classification subject: English grammar, math hint, independent confidence, no write on inspection, explicit parent save and subject filters.');
    console.log('PASS DeepSeek gateway: two OTP families, three successful local model responses and one simulated HTTP 400 input refusal. Refusal redacted, replay reused receipt. Monthly request limit and monthly budget independently blocked new calls. One request remained when the budget was exhausted. Second family kept AI off. Household usage 4/0. External provider calls: 0.');
  } finally {
    await edge?.stop();
    await closeServer(modelProxy);
  }
});
