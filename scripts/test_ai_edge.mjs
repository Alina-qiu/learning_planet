import assert from 'node:assert/strict';
import {createServer} from 'node:http';
import {spawn} from 'node:child_process';
import {once} from 'node:events';
import {resolve} from 'node:path';
import {randomUUID} from 'node:crypto';
import {weeklyInput,weeklyValue} from './fixtures/weekly_report.mjs';

const user=randomUUID(), childId=randomUUID(), session=randomUUID(), service='local-ai-service';
const token=`header.${Buffer.from(JSON.stringify({sub:user,session_id:session})).toString('base64url')}.signature`;
const classification={subject:'math',text:'1 + 2 = ?'};
const similar={...classification,kind:'similar',source_question_id:randomUUID(),source_version:0,knowledge_point:'加法',difficulty:'easy'};
const prompts=['question-structure-v2','similar-question-v1','weekly-report-v1'];
const inputFor=[classification,similar,weeklyInput];
const values=[
  {subject:{value:'math',confidence:.93},knowledge_points:['加法'],difficulty:'easy',error_reasons:['unknown'],confidence:.8,safety_flags:[]},
  {prompt:'3+4=?',answers:['7'],explanation:'3与4相加等于7',knowledge_point:'加法',difficulty:'easy',confidence:.8,safety_flags:[]},
  weeklyValue,
];
const claims=new Map(), completions=new Map(), sent=[];
let selected='openai', claimCalls=0, lastProviders, outcome='ok';
let authBusy=false, claimFailure, loseClaimResponse=false;

const mock=createServer(async(req,res)=>{
  const chunks=[];for await(const v of req)chunks.push(v);
  const text=Buffer.concat(chunks).toString(); const body=text?JSON.parse(text):{};
  const path=new URL(req.url,'http://localhost').pathname;
  const reply=(code,value)=>{res.writeHead(code,{'Content-Type':'application/json'});res.end(JSON.stringify(value));};
  if(path==='/auth/v1/user' && authBusy) return reply(429,{message:'Auth busy'});
  if(path==='/auth/v1/user') return req.headers.authorization===`Bearer ${token}`
    ?reply(200,{id:user,aud:'authenticated',app_metadata:{},user_metadata:{},created_at:'2026-01-01T00:00:00Z'}) :reply(401,{});
  if(path==='/rest/v1/rpc/claim_ai_analysis') {
    assert.equal(req.headers.authorization,`Bearer ${service}`); claimCalls++;
    assert.equal(body.caller_id,user);assert.equal(body.caller_session,session);assert.equal(body.target_child_id,childId);
    assert.equal(body.classification_prompt_version, body.input.kind ? undefined : prompts[0]);
    lastProviders=body.available_providers;
    if(claimFailure) return reply(claimFailure.status, claimFailure.error);
    const id=body.request_id;
    if(claims.has(id))return reply(200,{request_id:id,child_id:childId,status:claims.get(id)});
    if(!lastProviders.includes(selected))return reply(400,{message:'AI_UNAVAILABLE',code:'P0001'});
    claims.set(id,'running');
    if(loseClaimResponse) return reply(504,{message:'gateway timeout',code:'PGRST003'});
    const i=body.input.kind==='weekly_report'?2:body.input.kind==='similar'?1:0;
    return reply(200,{request_id:id,child_id:childId,status:'claimed',token:'private-claim',
      model:selected==='deepseek'?'deepseek-flash':'test-model',provider:selected,grade:3,prompt_version:prompts[i]});
  }
  if(path==='/provider'||path==='/deepseek-provider') {
    const deep=path==='/deepseek-provider';
    assert.equal(req.headers.authorization,deep?'Bearer local-deepseek-key':'Bearer local-openai-key');
    sent.push({provider:deep?'deepseek':'openai',body});
    if(outcome==='failure')return reply(503,{error:'private provider error'});
    if(outcome==='input_filtered')return reply(400,{error:{message:'Content Exists Risk',type:'invalid_request_error'}});
    if(outcome==='filtered')return reply(200,{status:'incomplete',incomplete_details:{reason:'content_filter'},output:[]});
    const i=['question_analysis','similar_question','weekly_report'].indexOf(body.text.format.name);assert.ok(i>=0);
    return reply(200,{status:'completed',output:[{type:'message',content:[{type:'output_text',text:JSON.stringify(values[i])}]}]});
  }
  if(path==='/rest/v1/rpc/finish_ai_analysis') {
    assert.equal(req.headers.authorization,`Bearer ${service}`);assert.equal(body.token,'private-claim');
    assert.equal(claims.get(body.request_id),'running');
    completions.set(body.request_id,body.output);
    claims.set(body.request_id,body.output===null?'failed':'completed');
    return reply(200,null);
  }
  return reply(404,{});
});
await new Promise(r=>mock.listen(0,'127.0.0.1',r));const port=mock.address().port;
const executable=process.platform==='win32'?resolve('node_modules/deno/deno.exe'):resolve('node_modules/.bin/deno');
const wait=ms=>new Promise(r=>setTimeout(r,ms));
const submission=input=>({request_id:randomUUID(),child_id:childId,consent:true,generation:0,input});

async function withEdge(keys,exercise) {
  const reserve=createServer();await new Promise(r=>reserve.listen(0,'127.0.0.1',r));
  const edgePort=reserve.address().port;await new Promise(r=>reserve.close(r));
  const child=spawn(executable,['run','--cached-only','--config','supabase/functions/worksheet-render/deno.json',
    '--allow-env=SUPABASE_URL,SUPABASE_ANON_KEY,SUPABASE_SERVICE_ROLE_KEY,TEST_EDGE_PORT,TEST_EDGE_KIND,OPENAI_API_KEY,DEEPSEEK_API_KEY',
    `--allow-net=127.0.0.1:${port},127.0.0.1:${edgePort}`,`--allow-read=${resolve('supabase/functions')}`,'scripts/fixtures/edge_bootstrap.mjs'],
    {windowsHide:true,env:{...process.env,SUPABASE_URL:`http://127.0.0.1:${port}`,SUPABASE_ANON_KEY:'local-anon',SUPABASE_SERVICE_ROLE_KEY:service,
      TEST_EDGE_KIND:'ai',TEST_EDGE_PORT:String(edgePort),OPENAI_API_KEY:'',DEEPSEEK_API_KEY:'',...keys},stdio:['ignore','pipe','pipe']});
  let logs='';child.stdout.on('data',v=>logs+=v);child.stderr.on('data',v=>logs+=v);
  const exited=once(child,'exit'), url=`http://127.0.0.1:${edgePort}`;
  const submit=(body,auth=token)=>fetch(url,{method:'POST',headers:auth?{Authorization:`Bearer ${auth}`}:{},body:JSON.stringify(body)});
  try {
    let ready=false;
    for(let i=0;i<100&&!ready;i++){
      if(child.exitCode!==null)throw new Error(logs);
      try{ready=(await fetch(url,{method:'OPTIONS'})).status===204;}catch{await wait(100);}
    }
    assert.ok(ready,logs);
    await exercise(submit);
    for(const privateValue of ['1 + 2','local-openai-key','local-deepseek-key','private-claim','private provider error'])assert.ok(!logs.includes(privateValue));
  } finally {child.kill();await exited;}
}

async function completed(submit,body){
  const response=await submit(body);
  assert.equal(response.status,202);
  assert.deepEqual(await response.json(),{request_id:body.request_id,child_id:childId,status:'running'});
  for(let i=0;i<100&&!completions.has(body.request_id);i++)await wait(30);
  assert.ok(completions.has(body.request_id));
  return completions.get(body.request_id);
}

try {
  let replay;
  await withEdge({OPENAI_API_KEY:'local-openai-key',DEEPSEEK_API_KEY:'local-deepseek-key'},async submit=>{
    const body=submission(classification);
    assert.equal((await submit(body,null)).status,401);assert.equal((await submit(body,'invalid')).status,401);
    for(const extra of [{consent:false},{input:{...classification,nickname:'private'}},{provider:'deepseek'}])
      assert.equal((await submit({...body,...extra})).status,400);
    assert.equal(claimCalls,0);
    authBusy=true;
    const busy=await submit(body);
    assert.equal(busy.status,503);
    assert.deepEqual(await busy.json(),{error:'AI_INSPECT_ORIGINAL_REQUEST'});
    assert.equal(claimCalls,0);
    authBusy=false;
    for (const [status, code, message, expectedStatus, expectedError] of [
      [400,'P0001','AI_DISABLED',403,'AI_DISABLED'],
      [400,'P0001','AI_LIMIT_REACHED',403,'AI_LIMIT_REACHED'],
      [400,'P0001','AI_UNAVAILABLE',403,'AI_UNAVAILABLE'],
      [400,'P0001','AI_REPORT_CHANGED',403,'AI_REPORT_CHANGED'],
      [400,'P0001','原题已变化，请重新打开相似题',403,'AI_SOURCE_CHANGED'],
      [403,'42501','Parent authorization required or expired',403,'AI_ACCESS_DENIED'],
      [503,'PGRST003','gateway unavailable AI_LIMIT_REACHED',503,'AI_INSPECT_ORIGINAL_REQUEST'],
    ]) {
      claimFailure={status, error:{code,message}};
      const denied=await submit(body);
      assert.equal(denied.status,expectedStatus);
      assert.deepEqual(await denied.json(),{error:expectedError});
    }
    claimFailure=undefined;
    assert.equal(claims.size,0);
    assert.equal(sent.length,0);
    const lost=submission(classification);
    loseClaimResponse=true;
    const unknown=await submit(lost);
    assert.equal(unknown.status,503);
    assert.deepEqual(await unknown.json(),{error:'AI_INSPECT_ORIGINAL_REQUEST'});
    loseClaimResponse=false;
    assert.deepEqual(await (await submit(lost)).json(),{request_id:lost.request_id,child_id:childId,status:'running'});
    assert.equal(sent.length,0);
    for(const provider of ['openai','deepseek']) {
      selected=provider;
      for(const [i,input] of inputFor.entries()) {
        replay=submission(input);const before=sent.length;
        const output=await completed(submit,replay);
        assert.deepEqual(lastProviders,['openai','deepseek']);
        assert.equal(output.prompt_version,prompts[i]);assert.equal(output.model_version,provider==='deepseek'?'deepseek-flash':'test-model');
        if (i === 0) assert.deepEqual(output.structured_output.subject,values[0].subject);
        assert.equal(sent.at(-1).provider,provider);
        const request=sent.at(-1).body;
        const projected=[{grade:3,...classification},{grade:3,...classification,knowledge_point:'加法',difficulty:'easy'},weeklyInput.snapshot];
        assert.deepEqual(JSON.parse(request.input),projected[i]);
        assert.equal(request.text.format.strict,provider==='deepseek'?undefined:true);
        assert.equal(request.store,false);assert.equal(request.tools,undefined);
        assert.equal((await submit(replay)).status,200);assert.equal(sent.length,before+1);
      }
    }
    for(const phase of ['filtered','input_filtered']){
      outcome=phase;const filtered=await completed(submit,submission(classification));
      assert.deepEqual(filtered.safety_flags,['refused']);assert.equal(filtered.raw_output,'');assert.equal(filtered.confidence,0);
      assert.equal(filtered.structured_output.subject,null);
    }
    outcome='failure';const failed=submission(classification), before=sent.length;
    assert.equal(await completed(submit,failed),null);assert.equal((await (await submit(failed)).json()).status,'failed');
    assert.equal(sent.length,before+1);outcome='ok';
  });
  await withEdge({DEEPSEEK_API_KEY:'local-deepseek-key'},async submit=>{
    const before=sent.length;
    selected='openai';const missing=submission(classification), denied=await submit(missing);
    assert.equal(denied.status,403);assert.deepEqual(await denied.json(),{error:'AI_UNAVAILABLE'});assert.equal(claims.has(missing.request_id),false);
    assert.deepEqual(lastProviders,['deepseek']);assert.equal(sent.length,before);
    selected='deepseek';await completed(submit,submission(classification));assert.equal(sent.length,before+1);
  });
  await withEdge({},async submit=>{
    const before=sent.length;assert.equal((await (await submit(replay)).json()).status,'completed');
    assert.deepEqual(lastProviders,[]);assert.equal((await submit(submission(classification))).status,403);assert.equal(sent.length,before);
  });
  console.log('AI Edge HTTP checks passed for both Responses providers and all three purposes, key isolation, safety, single dispatch and keyless replay. All HTTP is loopback.');
} finally {mock.closeAllConnections?.();await new Promise(r=>mock.close(r));}
