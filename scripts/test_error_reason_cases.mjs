import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';

export async function errorReasonCases({client,scalar,login,denied,check,otherUid}) {
  const user=randomUUID(),auth=()=>login(user,'reason-tags');
  await client.query('reset role');await client.query('insert into auth.users values($1,$2)',[user,'reason-tags@example.test']);
  await auth();await scalar("select public.onboard_family('Reason family','Asia/Shanghai','Child',3::smallint)");
  const family=await scalar('select id from public.families where owner_user_id=$1',[user]);
  const child=await scalar('select id from public.children where family_id=$1',[family]);
  await scalar("select public.set_parent_pin($1,'1234')",[family]);await scalar("select public.verify_parent_pin($1,'1234')",[family]);
  const tags=['reading','concept','calculation','handwriting','memory','other'];
  const config={kind:'question',subject:'math',prompt:'2+3=?',answers:['5'],error_reason:'书写与记忆待核对'};
  const save=(value=config,id=null)=>scalar('select public.save_review_question($1,$2,$3)',[child,value,id]);
  const read=id=>scalar('select public.review_question_editor($1)',[id]);
  let question;
  await check('manual editor retries create and edit once, keep failed requests correctable and require the current PIN', async () => {
    const request = randomUUID();
    const manual = (payload, key = request, id = null) =>
      scalar('select public.save_manual_review_question($1,$2,$3,$4)', [child, payload, key, id]);
    await assert.rejects(manual({...config, answers: []}));
    const saved = await manual(config);
    const initial = await read(saved);
    assert.equal(await manual(config), saved);
    assert.equal((await read(saved)).content_version, initial.content_version);
    await assert.rejects(manual({...config, prompt: 'changed after acknowledgement loss'}), {code: '22023'});
    const editRequest = randomUUID();
    const edit = {...config, prompt: 'new version', expected_version: initial.content_version};
    await manual(edit, editRequest, saved);
    await manual(edit, editRequest, saved);
    assert.equal((await read(saved)).content_version, initial.content_version + 1);
    assert.equal(await scalar('select count(*)::int from public.wrong_questions where child_id=$1', [child]), 1);
    await denied('select * from public.manual_review_save_receipts');
    await login(user, 'no-pin');
    await assert.rejects(manual(config), {code: '42501'});
    await login(otherUid);
    await assert.rejects(manual(config), {code: '42501'});
    await auth();
  });
  await check('six reviewed error labels remain separate from legacy notes and do not issue rewards',async()=>{
    question=await save();assert.deepEqual((await read(question)).error_reason_tags,[]);
    const row=await read(question);
    await save({...config,error_reason_tags:[...tags].reverse(),expected_version:row.content_version},question);
    const updated=await read(question);assert.deepEqual(updated.error_reason_tags,tags);assert.equal(updated.error_reason,config.error_reason);
    assert.equal(updated.content_version,row.content_version+1);
    assert.equal(await scalar('select count(*)::int from public.ledger_entries where child_id=$1',[child]),0);
    // An old client which omits this new field preserves the explicit labels.
    await save(config,question);assert.deepEqual((await read(question)).error_reason_tags,tags);
    await save({...config,error_reason_tags:[]},question);assert.deepEqual((await read(question)).error_reason_tags,[]);
  });
  await check('legacy and current editors compare the stored fields, including answer-only and metadata-only changes', async () => {
    let payload = {...config, answers: ['5', 'five'], knowledge_point: '加法', difficulty: 'hard',
      error_reason_tags: ['reading', 'calculation']};
    const id = await save(payload);
    const before = await read(id);
    const legacy = {...config, answers: [' 5 ', 'five'], prompt: '  ' + config.prompt, knowledge_point: ' 加法 '};
    await save(legacy, id);
    await save({...payload, error_reason_tags: ['calculation','reading']}, id);
    assert.deepEqual(await read(id), before);
    let version = before.content_version;
    for (const [field, value, stored] of [
      ['subject', 'chinese', 'subject'], ['prompt', '新题干', 'final_text'],
      ['answers', ['five', '5'], 'answers'], ['context', '新语境', 'pronunciation_context'],
      ['knowledge_point', '', 'knowledge_point'], ['explanation', '新解析', 'explanation'],
      ['error_reason', '新原因', 'error_reason'], ['error_reason_tags', [], 'error_reason_tags'],
      ['difficulty', 'easy', 'difficulty'],
    ]) {
      payload = {...payload, [field]: value, expected_version: version};
      await save(payload, id);
      const changed = await read(id);
      assert.equal(changed.content_version, ++version, field);
      assert.deepEqual(changed[stored], field === 'knowledge_point' ? null : value);
      await save({...payload, expected_version: version}, id);
      assert.deepEqual(await read(id), changed);
    }
    const pinyin = {...payload, kind: 'pinyin', prompt: '重', answers: ['chóng'],
      context: '重复', pronunciation_confirmed: true, expected_version: version};
    await save(pinyin, id);
    const converted = await read(id);
    assert.equal(converted.content_version, version + 1);
    const confirmed = {...pinyin, expected_version: converted.content_version};
    await save(confirmed, id);
    await assert.rejects(save({...confirmed, pronunciation_confirmed: false}, id), /确认标准读音/);
    assert.deepEqual(await read(id), converted);
  });
  await check('invalid labels and stale edits roll back atomically; PIN and family boundaries remain required',async()=>{
    const before=await read(question),count=await scalar('select count(*)::int from public.wrong_questions where child_id=$1',[child]);
    for(const invalid of [null,'reading',{},[null],[true],['method'],['memory','memory'],[...tags,'other']]) {
      await denied('select public.save_review_question($1,$2)',[child,{...config,error_reason_tags:invalid}]);
    }
    assert.equal(await scalar('select count(*)::int from public.wrong_questions where child_id=$1',[child]),count);
    await save({...config,error_reason_tags:['memory'],expected_version:before.content_version},question);
    await denied('select public.save_review_question($1,$2,$3)',[child,{...config,prompt:'stale',error_reason_tags:['reading'],expected_version:before.content_version},question]);
    assert.deepEqual((await read(question)).error_reason_tags,['memory']);assert.equal((await read(question)).final_text,config.prompt);
    await denied('select public.save_review_question_before_reason_tags($1,$2,$3)',[child,config,question]);
    await login(user,'no-pin');await denied('select public.save_review_question($1,$2,$3)',[child,config,question]);
    await login(otherUid);await denied('select public.save_review_question($1,$2,$3)',[child,config,question]);await auth();
  });
  await check('OCR retries cannot replace labels and child exports include the reviewed label column',async()=>{
    const draftId=randomUUID();
    const draft=await scalar('select public.begin_question_media_upload($1,$2,$3)',[child,draftId,'a'.repeat(64)]);
    for(const name of [draft.original_path,draft.processed_path]) await client.query("insert into storage.objects(bucket_id,name) values('wrong-question-images',$1)",[name]);
    await scalar('select public.record_question_ocr($1,$2)',[draftId,{text:'2+3=?'}]);
    const ocrConfig={...config,ocr_draft_id:draftId,ocr_confirmed:true,error_reason_tags:['handwriting']};
    const ocrQuestion=await save(ocrConfig);
    assert.equal(await save({...ocrConfig,error_reason_tags:['memory']}),ocrQuestion);
    assert.deepEqual((await read(ocrQuestion)).error_reason_tags,['handwriting']);
    const opened = await read(ocrQuestion);
    const linkedDraft = () => scalar('select to_jsonb(d) from public.question_ocr_drafts d where id=$1', [draftId]);
    const original = await linkedDraft();
    await scalar('select public.save_manual_review_question($1,$2,$3,$4)', [child, {
      ...config, expected_version: opened.content_version, error_reason_tags: opened.error_reason_tags,
    }, randomUUID(), ocrQuestion]);
    assert.deepEqual(await read(ocrQuestion), opened);
    assert.deepEqual(await linkedDraft(), original);
    assert.equal(original.question_id, ocrQuestion);
    assert.equal(original.original_path, draft.original_path);
    assert.equal(original.processed_path, draft.processed_path);
    await client.query('reset role');
    const exported=(await scalar('select public.child_export_source($1)',[child])).find(section=>section.name==='wrong_questions');
    assert.ok(exported.columns.includes('error_reason_tags'));
    assert.deepEqual(exported.rows.find(row=>row.id===ocrQuestion).error_reason_tags,['handwriting']);
    await auth();
  });
}
