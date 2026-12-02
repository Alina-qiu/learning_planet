import assert from 'node:assert/strict';
import { analysisSchema, classificationAnalyzer, openAiAnalyzer, executeAnalysis, normalizeAnalysis, validateInput, boundedText } from '../supabase/functions/_shared/ai_analysis.mjs';
const input={text:'8 + 7 = ?',subject:'math'};
const value={subject:{value:'math',confidence:.92},knowledge_points:['进位加法'],difficulty:'easy',error_reasons:['calculation'],confidence:.7,safety_flags:[]};
const claim={request_id:'request',token:'token',model:'test-model',grade:2};
let sent, calls=0;
const fetcher=async(url,options)=>{
  calls++; sent=JSON.parse(options.body);
  assert.equal(url,'https://api.openai.com/v1/responses');
  assert.equal(options.headers.Authorization,'Bearer fake-key');
  return Response.json({status:'completed',output:[{type:'message',content:[{type:'output_text',text:JSON.stringify(value)}]}]});
};
const result=await openAiAnalyzer('fake-key',fetcher)({...claim,input:{...input,nickname:'DO NOT SEND',child_id:'private'}});
assert.deepEqual(JSON.parse(sent.input),{grade:2,...input}); assert.equal(JSON.stringify(sent).includes('DO NOT SEND'),false);
assert.equal(sent.store,false); assert.equal(sent.max_output_tokens,1500); assert.equal(sent.text.format.strict,true);
assert.equal(sent.tools,undefined); assert.equal(result.model_version,'test-model'); assert.equal(result.prompt_version,'question-structure-v2');
assert.equal(result.raw_output,JSON.stringify(value)); assert.equal(result.confidence,.7);
for (const subject of [null, {value:'english',confidence:.35}, {value:'chinese',confidence:0}, {value:'math',confidence:1}]) {
  assert.deepEqual(normalizeAnalysis({...value,subject},'test-model','raw').structured_output.subject,subject);
}
const {subject: ignored, ...missingSubject} = value;
assert.throws(() => normalizeAnalysis(missingSubject,'test-model','raw'));
for (const subject of ['math', [], {}, {value:'science',confidence:.8}, {value:'english'},
  {value:'math',confidence:null}, {value:'math',confidence:'1'}, {value:'chinese',confidence:NaN},
  {value:'chinese',confidence:-.01}, {value:'english',confidence:1.01}, {...value.subject,detail:'unrequested'}]) {
  assert.throws(() => normalizeAnalysis({...value,subject},'test-model','raw'));
}
for(const bad of [{...value,coins:10},{...value,confidence:2},{...value,confidence:NaN},
  {...value,difficulty:'expert'},{...value,knowledge_points:['x'.repeat(61)]}, {...value,error_reasons:['lazy']},
  {...value,safety_flags:['unsafe-unknown']}]) assert.throws(()=>normalizeAnalysis(bad,'test-model','raw'));
for(const flag of ['self_harm','violence','bullying','personal_data','not_a_question','refused']) {
  const safe=normalizeAnalysis({...value,safety_flags:[flag]},'test-model','PRIVATE RAW');
  assert.equal(safe.raw_output,''); assert.equal(safe.confidence,0); assert.deepEqual(safe.structured_output.knowledge_points,[]);
  assert.equal(safe.structured_output.subject,null);
}
for(const body of [{status:'incomplete',output:[]},{status:'completed',output:[]},
  {status:'completed',output:[{type:'message',content:[{type:'output_text',text:'not json'}]}]}]) {
  await assert.rejects(openAiAnalyzer('fake',async()=>Response.json(body))({...claim,input}));
}
const refusal=await openAiAnalyzer('fake',async()=>Response.json({status:'completed',output:[{type:'message',content:[{type:'refusal',refusal:'PRIVATE'}]}]}))({...claim,input});
assert.deepEqual(refusal.safety_flags,['refused']); assert.equal(refusal.raw_output,'');
assert.equal(validateInput(input),true); assert.equal(validateInput({...input,child_id:'secret'}),false); assert.equal(validateInput({...input,text:''}),false);
await assert.rejects(boundedText(new Response('x'.repeat(128)).body,127));
let analyzed=0, completed;
await executeAnalysis(claim,input,{analyze:async()=>{analyzed++;throw new Error('unknown provider outcome');},finish:async(id,token,output)=>{completed={id,token,output};}});
assert.equal(analyzed,1); assert.deepEqual(completed,{id:'request',token:'token',output:null});
await assert.rejects(executeAnalysis(claim,input,{analyze:async()=>{analyzed++;return result;},finish:async()=>{throw new Error('finish lost');}}));
assert.equal(analyzed,2,'a lost finish acknowledgement must not call the provider twice');
assert.equal(calls,1);
const deepClaim={...claim,model:'deepseek-flash',input};
const message=text=>({type:'message',content:[{type:'output_text',text}]});
const usage={input_tokens:64,input_tokens_details:{cached_tokens:8},output_tokens:32,
  output_tokens_details:{reasoning_tokens:0,safety_tokens:3},total_tokens:96};
const deep=classificationAnalyzer('deepseek','fixture-deep-key',async(url,options)=>{
  assert.equal(url,'https://api.deepseek.com/responses');assert.equal(options.headers.Authorization,'Bearer fixture-deep-key');
  assert.equal(options.redirect,'error');assert.ok(options.signal instanceof AbortSignal);
  const request=JSON.parse(options.body);
  assert.deepEqual(request.text.format,{type:'json_schema',name:'question_analysis',schema:analysisSchema});
  assert.deepEqual(request.reasoning,{effort:'none'});assert.deepEqual(request.safety_check,{level:'high'});
  assert.equal(request.model,deepClaim.model);assert.equal(request.store,false);assert.equal(request.max_output_tokens,1500);
  assert.deepEqual(JSON.parse(request.input),{grade:2,...input});
  return Response.json({object:'response',status:'completed',usage,output:[message(JSON.stringify(value))]});
});
assert.deepEqual(await deep(deepClaim),{...result,model_version:'deepseek-flash'});
for (const errorMessage of ['Content Exists Risk','Content Exists Risk (request_id: 4fc33ef9-0abd-4a7b-a6bc-109fad8718fd)']) {
  const rejected = await classificationAnalyzer('deepseek','fixture-deep-key',async () =>
    Response.json({error:{message:errorMessage,type:'invalid_request_error'}},{status:400}))(deepClaim);
  assert.deepEqual(rejected.safety_flags,['refused']);
  assert.equal(rejected.raw_output,'');
}
for (const response of [
  Response.json({error:{message:'Unsupported input containing Content Exists Risk'}},{status:400}),
  Response.json({error:{message:'Content Exists Risk'}},{status:503}),
  new Response('not json',{status:400}),
  new Response('x'.repeat(4097),{status:400}),
]) await assert.rejects(classificationAnalyzer('deepseek','fixture-deep-key',async()=>response)(deepClaim),
  {message:'AI_PROVIDER_FAILED'});
const reasoning={type:'reasoning',content:[{type:'reasoning_text',text:'PRIVATE'}],summary:[]};
assert.deepEqual(await classificationAnalyzer('deepseek','fixture-deep-key',async()=>Response.json({
  status:'completed',usage:{...usage,output_tokens_details:{reasoning_tokens:2,safety_tokens:3}},
  output:[reasoning,message(JSON.stringify(value))],
}))(deepClaim),{...result,model_version:'deepseek-flash'});
for(const payload of [
  {status:'incomplete',incomplete_details:{reason:'max_output_tokens'},output:[message(JSON.stringify(value))]},
  {status:'completed',output:[message(JSON.stringify({...value,confidence:2}))]},
  {status:'completed',output:[message('x'.repeat(6001))]},
  {status:'completed',output:[message('{}'),message('{}')]},
]) await assert.rejects(classificationAnalyzer('deepseek','fixture-deep-key',async()=>Response.json(payload))(deepClaim));
let paidAttempts=0,finishCount=0;
await executeAnalysis(deepClaim,input,{
  analyze:classificationAnalyzer('deepseek','fixture-deep-key',async()=>{paidAttempts++;throw new DOMException('timeout','TimeoutError');}),
  finish:async(id,token,output)=>{finishCount++;assert.equal(output,null);},
});
assert.equal(paidAttempts,1);assert.equal(finishCount,1);
console.log('AI adapter/worker checks passed: minimal input, strict contract, refusals, safety redaction, bounded payload, no automatic paid retries.');
