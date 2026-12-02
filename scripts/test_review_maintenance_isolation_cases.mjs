import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import pg from 'pg';
import {daytimeReviewZone} from './fixtures/review_generation.mjs';

export async function reviewMaintenanceIsolationCases({client, scalar, login, check}) {
  const zone = await daytimeReviewZone(scalar);
  const save = (child, prompt) => scalar('select public.save_review_question($1,$2)', [child,
    {kind:'question', subject:'math', prompt, answers:['2'], ocr_confirmed:true}]);
  async function household(label) {
    const user = randomUUID();
    await client.query('reset role');
    await client.query('insert into auth.users values($1,$2)', [user, user+'@example.test']);
    await login(user);
    const family = await scalar("select public.onboard_family($1,$2,'Kid',2::smallint)", [label, zone]);
    const child = await scalar('select id from public.children where family_id=$1', [family]);
    await scalar("select public.set_parent_pin($1,'2468')", [family]);
    await scalar("select public.verify_parent_pin($1,'2468')", [family]);
    const questions = [];
    for (const prompt of ['1 + 1', '2 + 0']) {
      questions.push(await save(child, prompt));
    }
    return {family, child, questions, user};
  }
  const tasks = async house => (await client.query(`select t.id, i.wrong_question_id
    from public.task_instances t left join public.task_review_items i on i.task_instance_id=t.id
    where t.child_id=$1 and t.source_type='automatic_wrong_review' order by i.sequence`, [house.child])).rows;
  async function completeQueue(house) {
    const rows = await tasks(house);
    assert.deepEqual(rows.map(row => row.wrong_question_id).sort(), [...house.questions].sort());
    assert.equal(new Set(rows.map(row => row.id)).size, 1);
    return rows;
  }
  const holder = new pg.Client(client.connectionParameters);
  await holder.connect();
  try {
    for (const [name, lock, key] of [
      ['family record', 'select id from public.families where id=$1 for update', house => house.family],
      ['review refresh', "select pg_advisory_xact_lock(hashtextextended('review:'||$1,0))", house => house.child],
      ['question being edited', 'select id from public.wrong_questions where id=$1 for update', house => house.questions[0]],
      ['answer being edited', 'select question_id from public.wrong_question_answers where question_id=$1 for update', house => house.questions[0]],
    ]) {
      await check('daily review for another family is generated during contention on '+name, async () => {
        const a = await household('Review A'), b = await household('Review B');
        await client.query('reset role');
        const claims = await scalar("select current_setting('request.jwt.claims')");
        assert.deepEqual(await tasks(a), []);
        assert.deepEqual(await tasks(b), []);
        await holder.query('begin');
        let firstQueue;
        try {
          await holder.query(lock, [key(a)]);
          await client.query("set statement_timeout='3s'");
          await scalar('select public.run_review_maintenance()');
          assert.deepEqual(await tasks(a), []);
          firstQueue = await completeQueue(b);
          assert.equal(await scalar("select current_setting('request.jwt.claims')"), claims);
        } finally {
          await holder.query('rollback');
          await client.query('reset statement_timeout');
        }
        await scalar('select public.run_review_maintenance()');
        const recovered = await completeQueue(a);
        await scalar('select public.run_review_maintenance()');
        assert.deepEqual(await tasks(a), recovered);
        assert.deepEqual(await tasks(b), firstQueue);
      });
    }
    await check('a blocked refresh preserves the entire unstarted queue while another family receives its new question', async () => {
      const a = await household('Existing A'), b = await household('Existing B');
      await client.query('reset role');
      await scalar('select public.run_review_maintenance()');
      const oldQueueA = await completeQueue(a), oldQueueB = await completeQueue(b);
      for (const house of [a,b]) {
        await login(house.user);
        house.questions.push(await save(house.child, '3 - 1'));
      }
      await client.query('reset role');
      await holder.query('begin');
      try {
        await holder.query('select id from public.wrong_questions where id=$1 for update', [a.questions[2]]);
        await client.query("set statement_timeout='3s'");
        await client.query("set lock_timeout='40ms'");
        await scalar('select public.run_review_maintenance()');
        assert.equal(await scalar("show lock_timeout"), '40ms');
        assert.deepEqual(await tasks(a), oldQueueA);
        assert.equal((await completeQueue(b))[0].id, oldQueueB[0].id);
      } finally {
        await holder.query('rollback');
        await client.query('reset statement_timeout');
        await client.query('reset lock_timeout');
      }
      await Promise.all([client,holder].map(c => c.query('select public.run_review_maintenance()')));
      assert.equal((await completeQueue(a))[0].id, oldQueueA[0].id);
      assert.equal((await completeQueue(b))[0].id, oldQueueB[0].id);
    });
  } finally {
    await holder.end();
    await login();
  }
}
