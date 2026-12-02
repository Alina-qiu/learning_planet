import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {daytimeReviewZone} from './fixtures/review_generation.mjs';

export async function reportMasteryCases({client, scalar, login, check}) {
  const [owner, parent, neighbor] = Array.from({length: 3}, () => randomUUID());
  const auth = (user = owner, session = 'mastery-report') => login(user, session);
  const admin = () => client.query('reset role');
  await admin();
  for (const user of [owner, parent, neighbor]) {
    await client.query('insert into auth.users values($1,$2)', [user, user+'@example.test']);
  }
  const zone = await daytimeReviewZone(scalar);
  const household = async user => {
    await auth(user);
    const family = await scalar("select public.onboard_family('Mastery',$1,'Learner',2::smallint)", [zone]);
    await scalar("select public.set_parent_pin($1,'2468')", [family]);
    await scalar("select public.verify_parent_pin($1,'2468')", [family]);
    return {family, child: await scalar('select id from public.children where family_id=$1', [family])};
  };
  const second = await household(neighbor);
  const {family, child} = await household(owner);
  const sibling = await scalar("select public.create_child($1,'Sibling',2::smallint)", [family]);
  const report = (id = child, period = 'day', date = null) =>
    scalar('select public.learning_report($1,$2,$3)', [id, period, date]);
  const config = {kind: 'question', subject: 'math', prompt: '3+4', answers: ['7']};
  const save = (id, question = config) => scalar('select public.save_review_question($1,$2)', [id, question]);
  const empty = {total: 0, unmastered: 0, practicing: 0, review_due: 0, mastered: 0};
  let question, finalTask;
  await check('mastery report distinguishes an empty bank from confirmed original questions in all three periods', async () => {
    const initial = await report();
    assert.deepEqual(initial.mastery, {version: 'mastery-v1', as_of_date: initial.today,
      current: empty, period: {mastered_questions: 0}});
    question = await save(child, {...config, knowledge_point:'加法'});
    for (const period of ['day','week','month']) {
      const r = await report(child, period);
      assert.deepEqual(r.mastery.current, {...empty, total: 1, review_due: 1});
      assert.equal(r.mastery.as_of_date, r.today);
      assert.equal(r.mastery.period.mastered_questions, 0);
    }
  });
  await check('only monthly reports include current knowledge point mastery even in a month without activity', async () => {
    const r = await report(child,'month','2020-02-01');
    assert.deepEqual(r.knowledge.subjects, []);
    assert.deepEqual(r.knowledge_mastery, {
      version:'knowledge-mastery-v1', as_of_date:r.today,
      points:[{subject:'math',knowledge_point:'加法', ...empty, total:1, review_due:1}],
    });
    assert.deepEqual((await report(sibling,'month')).knowledge_mastery.points, []);
    for (const period of ['day','week']) assert.equal(Object.hasOwn(await report(child,period),'knowledge_mastery'),false);
  });
  await check('five actual graded stages count one mastered question only at the correct 30-day retest', async () => {
    for (let stage = 0; stage <= 4; stage++) {
      const task = await scalar('select public.generate_daily_wrong_review_task($1)', [child]);
      const original = await scalar('select public.load_review_task($1)', [task]);
      assert.equal(original.items[0].review_step_snapshot, stage);
      await scalar('select public.start_task($1)', [task]);
      const command = randomUUID();
      const answer = () => scalar('select public.submit_review_answer($1,$2,$3,$4,3::smallint)', [task,question,'7',command]);
      await answer(); await answer();
      const r = await report();
      const count = stage === 4 ? 1 : 0;
      assert.deepEqual(r.mastery.current, {...empty, total: 1, practicing: 1-count, mastered: count});
      assert.equal(r.mastery.period.mastered_questions, count);
      for (const period of ['day','week','month']) {
        const current = period === 'day' ? r : await report(child,period);
        assert.deepEqual(current.reviews,{answered:stage,correct:stage,accuracy:stage ? 1 : null});
        if (period === 'month') {
          assert.equal(current.knowledge.answered,stage);
          assert.equal(current.knowledge.correct,stage);
        }
      }
      const {input} = await scalar('select public.weekly_report_ai_context($1,null)',[child]);
      assert.deepEqual(input.snapshot.reviews,{answered:stage,correct:stage});
      assert.deepEqual((await report(sibling)).reviews,{answered:0,correct:0,accuracy:null});
      if (stage === 4) {
        finalTask = task;
      } else {
        // Advance only the privileged fixture's dates. Each phase is generated, frozen,
        // started, answered and settled by the production RPCs.
        await admin();
        const gap = await scalar('select (review_due_at at time zone $2)::date - (now() at time zone $2)::date from public.wrong_questions where id=$1', [question,zone]);
        assert.equal(gap, [1,3,7,30][stage]);
        await client.query('update public.task_instances set due_date=due_date-$2::int,idempotency_key=$3 where id=$1', [task,stage+1,randomUUID()]);
        await client.query("update public.wrong_questions set review_due_at=now()-interval '1 minute' where id=$1", [question]);
        await auth();
      }
    }
    const old = await report(child,'day','2026-03-08');
    assert.equal(old.mastery.current.mastered, 1);
    assert.equal(old.mastery.period.mastered_questions, 0);
    const pastMonth = await report(child,'month','2020-02-01');
    assert.deepEqual(pastMonth.knowledge_mastery.points, [{subject:'math',knowledge_point:'加法', ...empty,total:1,mastered:1}]);
  });
  await check('current mastery excludes other children, drafts, pinyin, AI exercises, archived and deleting records', async () => {
    await save(sibling);
    const future = await save(child);
    const practicing = await save(child);
    const deleting = await save(child);
    const similar = await save(child);
    const pinyin = await save(child,{kind:'pinyin',subject:'chinese',prompt:'绿叶',answers:['lǜ yè'],context:'春天的绿叶',pronunciation_confirmed:true});
    await admin();
    await client.query("insert into public.family_members values($1,$2,'parent')", [family,parent]);
    await client.query("insert into public.question_ocr_drafts(id,child_id,owner_id,original_path,processed_path,requires_parent_review,submitted_at,child_submission) values($1,$2,$3,'original.jpg','processed.jpg',true,now(),$4)", [randomUUID(),child,owner,config]);
    await client.query("update public.wrong_questions set mastery_status='review_due',review_due_at=now()+interval '3 days',review_attempts=case when id=$2 then 1 else 0 end where id=any($1::uuid[])", [[future,practicing],practicing]);
    await client.query('update public.wrong_questions set deleting=true where id=$1', [deleting]);
    await client.query("update public.wrong_questions set ai_generated=true,mastery_status='mastered' where id=$1", [similar]);
    await client.query("update public.wrong_questions set mastery_status='mastered' where id=$1", [pinyin]);
    await client.query('update public.wrong_questions set archived=true where id=$1', [question]);
    await auth();
    const r = await report();
    assert.deepEqual(r.mastery.current, {...empty, total:2, unmastered:1, practicing:1});
    assert.equal(r.mastery.period.mastered_questions, 1);
    assert.equal((await report(sibling)).mastery.current.review_due, 1);
    const month = await report(child,'month');
    assert.deepEqual(month.knowledge_mastery.points,[{subject:'math',knowledge_point:'', ...month.mastery.current}]);
    assert.equal(month.mastery.period.mastered_questions,1);
    await admin();
    await client.query('begin');
    await client.query('update public.wrong_questions set deleting=true where id=$1', [question]);
    await auth();
    assert.equal((await report()).mastery.period.mastered_questions, 0);
    await client.query('rollback');
    await auth();
  });
  await check('mastery history uses family-day bounds and verifiable unique source questions', async () => {
    await admin();
    await client.query("update public.families set timezone='America/New_York' where id=$1", [family]);
    await client.query("update public.task_review_items set answered_at='2026-03-08T05:00:00Z' where task_instance_id=$1", [finalTask]);
    // Preserve the known-good event and independently place duplicate, stale, legacy,
    // wrong, AI and pinyin snapshots around a 23-hour family day.
    const following = await scalar("insert into public.wrong_questions(child_id,subject,final_text) values($1,'math','Next day') returning id", [child]);
    const fixtures = [
      [question,'2026-03-09T03:59:59Z','already_rewarded',true,4],
      [following,'2026-03-09T04:00:00Z','eligible',true,4],
    ];
    for (const [status, result, stage, kind, generated] of [
      ['stale',true,4,'question',false], ['legacy',true,null,'question',false],
      ['wrong',false,4,'question',false], ['awarded',true,3,'question',false],
      ['awarded',true,4,'pinyin',false], ['awarded',true,4,'question',true],
    ]) {
      const id = await scalar("insert into public.wrong_questions(child_id,subject,final_text,review_kind,ai_generated) values($1,'chinese','fixture',$2,$3) returning id", [child,kind,generated]);
      fixtures.push([id,'2026-03-08T15:00:00Z',status,result,stage]);
    }
    let index = 0;
    for (const [id, instant, status, result, stage] of fixtures) {
      const task = await scalar(`insert into public.task_instances(child_id,title,due_date,source_type,idempotency_key,review_reward_policy)
        values($1,'Stored snapshot',date '2001-01-01'+$2::int,'automatic_wrong_review',$3,$4) returning id`,
      [child,index++,randomUUID(),status === 'legacy' ? 1 : 2]);
      await client.query(`insert into public.task_review_items(task_instance_id,wrong_question_id,review_kind,sequence)
        select $1,id,review_kind,1 from public.wrong_questions where id=$2`, [task,id]);
      await client.query(`update public.task_review_items set result=$2,answered_at=$3,review_step_snapshot=$4,
        reward_stage=$4,reward_status=$5 where task_instance_id=$1`, [task,result,instant,stage,status]);
    }
    await auth();
    assert.equal((await report(child,'day','2026-03-07')).mastery.period.mastered_questions, 0);
    assert.equal((await report(child,'day','2026-03-08')).mastery.period.mastered_questions, 1);
    assert.equal((await report(child,'day','2026-03-09')).mastery.period.mastered_questions, 1);
    assert.equal((await report(child,'week','2026-03-09')).mastery.period.mastered_questions, 2);
  });
  await check('retest accuracy isolates graded follow-ups by child and local answer date, preserving unknown legacy stages', async () => {
    // The preceding case sets this family to America/New_York. March starts
    // at 05:00Z and ends at 04:00Z on April 1 after the spring transition.
    const learner = await scalar("select public.create_child($1,'Retest',2::smallint)",[family]);
    await admin();
    const fixtures = [
      [learner,'2026-03-01T04:59:59Z',2,true],
      [learner,'2026-03-01T05:00:00Z',1,false],
      [learner,'2026-03-01T06:00:00Z',0,true],
      [learner,'2026-03-01T07:00:00Z',null,true],
      [learner,'2026-03-01T08:00:00Z',2,null],
      [learner,null,2,true],
      [learner,'2026-04-01T03:59:59Z',4,true],
      [learner,'2026-04-01T04:00:00Z',2,false],
      [sibling,'2026-03-01T05:00:00Z',2,true],
    ];
    for (const [index,[target,instant,step,result]] of fixtures.entries()) {
      // Even the unclassifiable legacy question has since progressed to step 4.
      const id = await scalar(`insert into public.wrong_questions(child_id,subject,knowledge_point,final_text,review_step)
        values($1,'math','加法','3+4',$2) returning id`,[target,step ?? 4]);
      const task = await scalar(`insert into public.task_instances(child_id,title,due_date,source_type,idempotency_key,review_reward_policy)
        values($1,'Stored attempt',date '2005-01-01'+$2::int,'automatic_wrong_review',$3,$4) returning id`,
      [target,index,randomUUID(),step === null ? 1 : 2]);
      await client.query(`insert into public.task_review_items(task_instance_id,wrong_question_id,sequence,subject,knowledge_point,result,answered_at)
        values($1,$2,1,'math','加法',$3,$4)`,[task,id,result,instant]);
    }
    await auth();
    const wrong = {answered:1,correct:0,accuracy:0};
    const right = {answered:1,correct:1,accuracy:1};
    assert.deepEqual((await report(learner,'day','2026-02-28')).reviews,right);
    assert.deepEqual((await report(learner,'day','2026-03-01')).reviews,wrong);
    assert.deepEqual((await report(learner,'week','2026-03-31')).reviews,right);
    assert.deepEqual((await report(learner,'day','2026-04-01')).reviews,wrong);
    assert.deepEqual((await report(sibling,'month','2026-03-01')).reviews,right);
    const month = await report(learner,'month','2026-03-01');
    const expected = {answered:2,correct:1,accuracy:0.5};
    assert.deepEqual(month.reviews,expected);
    assert.deepEqual(month.knowledge.subjects[0].points,[{knowledge_point:'加法',added:0,...expected}]);
    const {input} = await scalar('select public.weekly_report_ai_context($1,$2)',[learner,'2026-03-31']);
    assert.deepEqual(input.snapshot.reviews,{answered:1,correct:1});
    for (const role of ['anon','authenticated','service_role']) {
      assert.equal(await scalar("select has_table_privilege($1,'public.report_retest_attempts','SELECT')",[role]),false);
    }
  });
  await check('ordinary PIN-authorized parent sees the same mastery, other households and lost PIN cannot read it', async () => {
    const expected = (await report()).mastery;
    const expectedPoints = (await report(child,'month')).knowledge_mastery;
    await auth(parent);
    await assert.rejects(report(), {code:'42501'});
    await scalar("select public.verify_parent_pin($1,'2468')", [family]);
    assert.deepEqual((await report()).mastery, expected);
    assert.deepEqual((await report(child,'month')).knowledge_mastery, expectedPoints);
    await auth(neighbor);
    assert.deepEqual((await report(second.child)).mastery.current, empty);
    await assert.rejects(report(), {code:'42501'});
    await assert.rejects(report(child,'month'), {code:'42501'});
    await auth(owner,'unverified-session');
    await assert.rejects(report(), {code:'42501'});
    await assert.rejects(report(child,'month'), {code:'42501'});
    for (const role of ['authenticated','anon','service_role']) {
      assert.equal(await scalar("select has_function_privilege($1,'public.learning_report_before_mastery(uuid,text,date)','EXECUTE')", [role]),false);
    }
    await auth();
  });
  await check('monthly point totals match every bank state across subjects, normalized labels and more than 200 groups', async () => {
    const id = await scalar("select public.create_child($1,'Many points',2::smallint)", [family]);
    await admin();
    await client.query(`insert into public.wrong_questions(child_id,subject,knowledge_point,final_text,created_at,mastery_status)
      select $1,'math','Point '||n,'private question',now()-interval '1 year','mastered' from generate_series(1,205) n`, [id]);
    await client.query(`insert into public.wrong_questions(child_id,subject,knowledge_point,final_text,mastery_status)
      values ($1,'math',' Point 1 ','private question','practicing'),
             ($1,'english','Point 1','private question','unmastered'),
             ($1,'english','  ','private question','unmastered')`, [id]);
    await auth();
    const r = await report(id,'month','2020-02-01');
    const points = r.knowledge_mastery.points;
    assert.equal(points.length,207);
    const find = (subject,label) => points.find(p=>p.subject === subject && p.knowledge_point === label);
    assert.deepEqual(find('math','Point 1'), {subject:'math',knowledge_point:'Point 1', ...empty,total:2,mastered:1,practicing:1});
    assert.deepEqual(find('english','Point 1'), {subject:'english',knowledge_point:'Point 1', ...empty,total:1,unmastered:1});
    assert.equal(find('english','').unmastered,1);
    for (const key of Object.keys(empty)) {
      assert.equal(points.reduce((n,p)=>n+p[key],0), r.mastery.current[key]);
    }
    assert.deepEqual((await report(id,'month')).knowledge_mastery, r.knowledge_mastery);
  });
}
