// Real OTP, PostgreSQL, Deno, private Storage and MinIO. Both PDF modes use
// the production renderer. The child account holds no active parent PIN.
import assert from 'node:assert/strict';
import {createHash,randomUUID} from 'node:crypto';
import {mkdir,readFile,writeFile} from 'node:fs/promises';
import {setTimeout as delay} from 'node:timers/promises';
import {PDFDocument} from 'pdf-lib';
import {renderWorksheet} from '../supabase/functions/_shared/worksheet_pdf.mjs';
import {withAuthBackend} from './fixtures/auth_backend.mjs';
import {createStorageBackend} from './fixtures/storage_backend.mjs';
import {realApiClient} from './fixtures/real_api_client.mjs';
import {startLocalEdge} from './fixtures/local_edge.mjs';
import {signedJwt} from './fixtures/http_test_tools.mjs';

await withAuthBackend(async (config,{database,secret,storage})=>{
  const sql=database.client;
  await sql.query('grant service_role to http_authenticator');
  const {rpc,account,family,api}=realApiClient(config);
  const user=await account(), other=await account(), home=await family(user);
  const question=async input=>rpc('save_review_question',user.token,{target_child_id:home.child,config:input});
  const first=await question({kind:'question',subject:'math',prompt:'12 + 8 = ?',answers:['20'],explanation:'SOLUTION_PRIVATE_729',ocr_confirmed:true});
  const word=await question({kind:'pinyin',subject:'chinese',prompt:'银行',context:'我去银行存钱。',answers:['yín háng'],pronunciation_confirmed:true});
  const adult=randomUUID(), adultSolutions=randomUUID(), id=randomUUID(), sibling=randomUUID();
  await rpc('request_worksheet',user.token,{target_child_id:home.child,question_ids:[first],request_id:adult,config:{include_answers:false}});
  await rpc('request_worksheet',user.token,{target_child_id:home.child,question_ids:[first],request_id:adultSolutions,
    config:{include_answers:true,include_explanations:true}});
  await rpc('revoke_parent_authorization',user.token,{target_family_id:home.id});
  const request={target_child_id:home.child,question_ids:[word,first],request_id:id};
  const make=()=>rpc('request_child_worksheet',user.token,request);
  assert.deepEqual(await Promise.all([make(),make()]),[id,id]);
  const target={target_child_id:home.child,target_worksheet_id:id};
  const read=()=>rpc('read_child_worksheet',user.token,target);
  assert.equal((await read()).status,'queued');
  const service=signedJwt(secret,{role:'service_role'});
  const edge=await startLocalEdge('worksheet',{url:config.url,anon:config.anon,service});
  const body={mode:'child',child_id:home.child,worksheet_id:id};
  const deny=async(token,args)=>assert.equal((await edge.post(token,args)).status,403);
  try {
    for(const key of [adult,adultSolutions]) {
      assert.equal((await edge.post(service,{worksheet_id:key})).status,202);
      let status;
      for(let n=0;n<300;n++){
        status=(await sql.query('select status from public.worksheet_jobs where id=$1',[key])).rows[0].status;
        if(status!=='running') break;
        await delay(100);
      }
      assert.equal(status,'ready');
    }
    for(const mode of ['child','child_download']) {
      await deny(other.token,{...body,mode});
      await deny(user.token,{...body,mode,child_id:sibling});
      await deny(user.token,{...body,mode,worksheet_id:adult});
      await deny(user.token,{...body,mode,worksheet_id:adultSolutions});
    }
    // A second parent logged into the same family still has a different creator ID.
    await sql.query("insert into public.family_members(family_id,user_id,role) values($1,$2,'parent')",[home.id,other.id]);
    await deny(other.token,body);
    await deny(other.token,{...body,mode:'child_download'});
    await deny(user.token,{worksheet_id:adult});
    assert.equal((await edge.post(user.token,body)).status,202);
    let manifest=await read();
    for(let i=0;i<300 && manifest.status==='running';i++) {await delay(100);manifest=await read();}
    assert.equal(manifest.status,'ready');
    assert.equal(manifest.pages,1);
    await deny(other.token,{...body,mode:'child_download'});
    await deny(user.token,{...body,mode:'child_download',child_id:sibling});
    assert.equal((await edge.post(user.token,body)).data.status,'ready');
    const rows=(await sql.query('select * from public.worksheet_items where worksheet_id=$1 order by sequence',[id])).rows;
    assert.deepEqual(rows.map(x=>[x.question_id,x.prompt,x.accepted_answers,x.explanation]),
      [[word,'银行',[],''],[first,'12 + 8 = ?',[],'']]);
    const job=(await sql.query('select * from public.worksheet_jobs where id=$1',[id])).rows[0];
    assert.equal(job.attempts,1);
    assert.equal(job.child_copy,true);
    assert.equal(job.config.pinyin_mode,'word_to_pinyin');
    assert.equal(job.config.include_answers,false);assert.equal(job.config.include_explanations,false);
    const font=await readFile('supabase/functions/worksheet-render/fonts/NotoSansSC-Regular.ttf');
    const expected=await renderWorksheet({id,created_at:job.created_at.toISOString(),config:job.config,items:rows},font);
    assert.ok(expected.trace.every(line=>line.section==='questions'));
    const printed=expected.trace.map(line=>line.text).join('\n');
    assert.match(printed,/银行/);
    assert.match(printed,/我去银行存钱。/);
    assert.match(printed,/12 \+ 8 = \?/);
    assert.doesNotMatch(printed,/参考答案|yín háng|SOLUTION_PRIVATE_729/);
    const expectedBytes=Buffer.from(expected.bytes);
    for(const accept of ['application/pdf','application/octet-stream']) {
      const response=await fetch('http://127.0.0.1:'+edge.port,{method:'POST',
        headers:{Authorization:'Bearer '+user.token,'Content-Type':'application/json',Accept:accept},
        body:JSON.stringify({...body,mode:'child_download'}),signal:AbortSignal.timeout(15000)});
      assert.equal(response.status,200);
      assert.equal(response.headers.get('content-type'),accept);
      assert.equal(response.headers.get('cache-control'),'no-store');
      const bytes=Buffer.from(await response.arrayBuffer());
      assert.equal(bytes.length,manifest.byte_size);
      assert.equal(createHash('sha256').update(bytes).digest('hex'),manifest.sha256);
      assert.deepEqual(bytes,expectedBytes);
      assert.equal((await PDFDocument.load(bytes)).getPageCount(),1);
      await mkdir('output/pdf',{recursive:true});
      await writeFile('output/pdf/child-public-practice.pdf',bytes);
    }
    const ordinary=await api('/rest/v1/worksheet_jobs?select=id',user.token);
    assert.deepEqual(ordinary.data,[]);
    const direct=await api('/storage/v1/object/authenticated/worksheets/'+job.pdf_path,user.token);
    assert.ok([400,403,404].includes(direct.status));
    await sql.query("update public.worksheet_jobs set expires_at=now()-interval '1 second' where id=$1",[id]);
    await deny(user.token,{...body,mode:'child_download'});
    const forbidden=await api('/rest/v1/rpc/read_child_worksheet',user.token,{method:'POST',body:target});
    assert.equal(forbidden.data.code,'42501');
    console.log('PASS child PDF: two concurrent requests froze one ordered answer-free snapshot, one render, two binary MIME types and identical verified PDF bytes. Child reads scoped to creator, target and child-copy origin.');

    const submit = (token, contents) => api('/rest/v1/rpc/request_child_worksheet',token,{method:'POST',body:contents});
    assert.equal((await submit(user.token,request)).status,410);
    const cleanup = await startLocalEdge('cleanup',{url:config.url,anon:config.anon,service});
    try {
      assert.equal((await cleanup.post(service,{mode:'drain'})).status,202);
      let tombstone;
      for (let n=0;n<300;n++) {
        tombstone=(await sql.query('select status,child_copy,config,question_ids,sha256 from public.worksheet_jobs where id=$1',[id])).rows[0];
        if (tombstone.status==='deleted') break;
        await delay(100);
      }
      assert.deepEqual(tombstone,{status:'deleted',child_copy:true,config:{},question_ids:[],sha256:null});
      assert.equal((await sql.query('select question_id from public.worksheet_items where worksheet_id=$1',[id])).rowCount,0);
      const files=await storage.inspectObjects();
      assert.equal(files.length,2);
      for(const retained of [adult,adultSolutions]) assert.ok(files.some(file=>file.key.includes(retained)));
      assert.equal((await submit(user.token,request)).status,410);
      await deny(user.token,{...body,mode:'child_download'});
      assert.equal((await sql.query('select id from public.worksheet_jobs')).rowCount,3);
      console.log('PASS expired child PDF: trusted retention erased the S3 object and question snapshots, preserved both adult files, and rejected the original idempotency key with HTTP 410 before and after deletion.');
    } finally {await cleanup.stop();}

    const sourceId=randomUUID();
    const sourceRequest={...request,question_ids:[word],request_id:sourceId};
    assert.equal(await rpc('request_child_worksheet',user.token,sourceRequest),sourceId);
    await sql.query('update public.wrong_questions set deleting=true where id=$1',[word]);
    const sourceBody={...body,worksheet_id:sourceId};
    await deny(user.token,{...sourceBody,mode:'child_download'});
    await deny(user.token,sourceBody);
    const missing = await submit(user.token,{...sourceRequest,request_id:randomUUID()});
    assert.equal(missing.status,410);
    assert.equal(missing.data.code,'PT410');
    assert.equal((await sql.query('select id from public.worksheet_jobs')).rowCount,4);
    console.log('PASS removed source: existing child copy cannot be claimed or downloaded, and a new selection is rejected with HTTP 410 without creating a job.');
  } finally {await edge.stop();}
},{createStorage:args=>createStorageBackend({...args,minimumObjects:1})});
