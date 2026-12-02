import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {daytimeReviewZone} from './fixtures/review_generation.mjs';

export async function pinyinGradingCases({client, scalar, login, denied, check}) {
  const user = randomUUID();
  const authorize = () => login(user, 'pinyin-grading');
  await client.query('reset role');
  const zone = await daytimeReviewZone(scalar);
  await client.query('insert into auth.users values($1,$2)', [user, user+'@example.test']);
  await authorize();
  const family = await scalar("select public.onboard_family('Pinyin trial',$1,'A',2::smallint)", [zone]);
  await scalar("select public.set_parent_pin($1,'2468')", [family]);
  await scalar("select public.verify_parent_pin($1,'2468')", [family]);
  const bank = {kind:'pinyin', subject:'chinese', prompt:'银行', context:'去银行存钱',
    answers:['yin2 hang2'], pronunciation_confirmed:true};
  async function fixture(settings = bank) {
    const child = await scalar("select public.create_child($1,'Pinyin',2::smallint)", [family]);
    const question = await scalar('select public.save_review_question($1,$2)', [child,settings]);
    const snapshot = await scalar('select public.task_sync_snapshot($1)', [child]);
    const task = snapshot.tasks.find(t => t.source_type === 'automatic_wrong_review');
    const questionVersion = await scalar('select content_version from public.wrong_questions where id=$1', [question]);
    const initialWrongCount = await scalar('select wrong_count from public.wrong_questions where id=$1', [question]);
    return {child,question,snapshot,task,questionVersion,initialWrongCount};
  }
  const start = f => scalar('select public.start_task($1)', [f.task.id]);
  const submit = (f, answer, id) => scalar('select public.submit_review_answer($1,$2,$3,$4,1::smallint)',
    [f.task.id,f.question,answer,id]);
  const wallet = child => scalar('select jsonb_build_array(coin_balance,xp) from public.wallets where child_id=$1', [child]);
  const progress = question => scalar(`select jsonb_build_array(review_attempts,wrong_count,
    review_step,last_answer_confidence,(review_due_at at time zone $2)::date = (now() at time zone $2)::date+1)
    from public.wrong_questions where id=$1`, [question,zone]);

  await check('frozen pinyin keys distinguish explicit tones, vowel boundaries, neutral syllables and malformed spellings', async () => {
    await client.query('reset role');
    for (const [key, input, matches] of [
      ['yín háng','yínháng',true], ['yin2 hang2','YÍNHÁNG',true], ['yín háng','yínháng'.normalize('NFD'),true],
      ['yín háng','yin2hang2',true], ['yín háng','yìn háng',false], ['yín háng','不知道',false],
      ['xī ān','xiān',false], ['xiān','xī’ān',false], ['xī ān','xī’ān',true], ['xī ān','xīān',false],
      ['mā ma','mā ma',true], ['mā ma','ma1ma0',true], ['mā ma','māma',false],
      ['lǜ shuǐ','LU:4SHUI3',true], ['lǜ shuǐ','lǜshuǐ',true], ['lǜ shuǐ','lǜ3 shuǐ',false],
      ['yín háng','yí nháng',false], ['yín háng','yínháng?',false], ['yín háng','yin2 hang',false],
    ]) {
      assert.equal(await scalar("select public.review_answer_matches($1,$2,'pinyin')", [key,input]), matches, key+' ← '+input);
    }
    await authorize();
  });

  await check('an ungradable parent key and blank or oversized child attempts are rejected before progression', async () => {
    const f = await fixture();
    for (const key of ['不知道','xīān','yín3']) {
      await denied('select public.save_review_question($1,$2)', [f.child,{...bank,answers:[key]}]);
    }
    await start(f);
    for (const input of ['', ' \t\n ', 'a'.repeat(501)]) {
      await denied('select public.submit_review_answer($1,$2,$3,$4)', [f.task.id,f.question,input,randomUUID()]);
    }
    const loaded = await scalar('select public.load_review_task($1)', [f.task.id]);
    assert.equal(loaded.task.status,'in_progress');
    assert.equal(loaded.items[0].result,null);
    assert.deepEqual(await wallet(f.child),[0,0]);
  });

  await check('online final pinyin attempts settle once against the frozen alternatives, including wrong non-pinyin input', async () => {
    for (const [input,correct] of [['yínháng',true],['不知道',false],['yín3 háng',false]]) {
      const f = await fixture({...bank,answers:['yín xíng',...bank.answers]});
      await start(f);
      const id = randomUUID();
      const result = await submit(f,input,id);
      assert.equal(result.task.status,'completed');
      assert.equal(result.items[0].result,correct);
      assert.equal(result.items[0].answer_text,input);
      assert.equal(result.items[0].answer_confidence,1);
      assert.deepEqual(await submit(f,input,id),result);
      assert.deepEqual(await wallet(f.child),correct ? [15,15] : [0,0]);
      assert.deepEqual(await progress(f.question),[1,f.initialWrongCount + (correct ? 0 : 1),correct ? 1 : 0,1,true]);
    }
  });

  await check('an already queued malformed pinyin answer completes offline replay without a conflict or a second reward', async () => {
    const f = await fixture();
    async function command(kind, preceding, fields = {}) {
      return {kind,task_id:f.task.id,command_id:randomUUID(),lease_id:f.snapshot.lease_id,
        expected_version:f.task.sync_version,predecessor_id:preceding?.command_id ?? null,
        occurred_at:await scalar('select clock_timestamp()::text'),...fields};
    }
    const apply = cmd => scalar('select public.apply_task_command($1)', [cmd]);
    const begun = await command('review_start',null);
    assert.equal((await apply(begun)).outcome,'applied');
    const answer = await command('review_answer',begun,{question_id:f.question,
      question_version:f.questionVersion,answer:'不知道',answer_confidence:1});
    const result = await apply(answer);
    assert.equal(result.outcome,'applied');
    assert.equal(result.review.task.status,'completed');
    assert.equal(result.review.items[0].result,false);
    assert.equal(result.review.items[0].answer_text,'不知道');
    const completion = await command('review_complete',answer);
    assert.equal((await apply(completion)).outcome,'already_completed');
    await apply(answer);
    await apply(completion);
    assert.deepEqual(await progress(f.question),[1,f.initialWrongCount+1,0,1,true]);
    assert.deepEqual(await wallet(f.child),[0,0]);
  });
}
