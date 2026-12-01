import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {readFile} from 'node:fs/promises';

export async function checkAiRetentionSchedule({client, family, child, user}) {
  let operations = await readFile(new URL('../supabase/operations/enable_task_maintenance.sql', import.meta.url), 'utf8');
  await client.query('begin');
  try {
    await client.query('reset role');
    const {rows:[{native}]} = await client.query(`select
      exists(select from pg_extension where extname='pg_cron') or
      (exists(select from pg_available_extensions where name='pg_cron') and
       'pg_cron'=any(string_to_array(replace(current_setting('shared_preload_libraries'),' ',''),','))) as native`);
    if (native) {
      await client.query('create extension if not exists pg_cron');
      await client.query("select cron.unschedule(jobid) from cron.job where username=current_user and jobname='learning-planet-ai-retention'");
    } else {
      // The Windows PostgreSQL fixture has no pg_cron binary. Substitute only the
      // named registration API; execute the SQL stored in the job against real rows.
      const install = /^create extension if not exists pg_cron;\s*$/gim;
      assert.equal([...operations.matchAll(install)].length, 1);
      operations = operations.replace(install, '');
      await client.query(`
        create schema cron;
        create table cron.job(jobid bigserial primary key, username name not null default current_user,
          jobname text not null, schedule text not null, command text not null, unique(username,jobname));
        create function cron.schedule(text,text,text) returns bigint language sql as $$
          insert into cron.job(jobname,schedule,command) values($1,$2,$3)
          on conflict(username,jobname) do update set schedule=excluded.schedule,command=excluded.command
          returning jobid;
        $$`);
    }
    console.log('AI retention schedule fixture: ' + (native ? 'installed pg_cron' : 'pg_cron named-job contract on PostgreSQL'));
    const jobs = async () => (await client.query('select jobid,jobname,schedule,command from cron.job where username=current_user order by jobname')).rows;
    await client.query("select cron.schedule('fixture-unrelated','5 1 * * *','select 1;')");
    const unrelated = (await jobs()).find(job => job.jobname === 'fixture-unrelated');
    await client.query(operations);
    const once = await jobs();
    await client.query(operations);
    assert.deepEqual(await jobs(), once);
    assert.deepEqual(once.find(job => job.jobname === unrelated.jobname), unrelated);
    for (const kind of ['task','review','reward','export']) {
      assert.ok(once.some(job => job.jobname === 'learning-planet-' + kind + '-maintenance'));
    }
    const retention = once.filter(job => job.jobname === 'learning-planet-ai-retention');
    assert.equal(retention.length, 1, 'late cron installation must register the AI purge');
    assert.equal(retention[0].schedule, '* * * * *');
    assert.equal(retention[0].command, 'select public.purge_expired_ai_output();');

    const examples = [
      ['classification','completed', {raw_output:'synthetic output'}],
      ['classification','running', null],
      ['weekly_report','running', {evidence:{synthetic:true}}],
      ['weekly_report','completed', {evidence:{synthetic:true},raw_output:'weekly output'}],
    ];
    const expected = new Map();
    for (const expired of [true,false]) {
      for (const [purpose,state,result] of examples) {
        const id = randomUUID();
        await client.query(`insert into public.ai_analysis_requests
          (id,family_id,child_id,owner_id,input_hash,policy_version,purpose,state,result,expires_at)
          values ($1,$2,$3,$4,'synthetic-hash',1,$5,$6,$7,now()+$8::interval)`,
          [id,family,child,user,purpose,state,result,expired ? '-1 minute' : '1 day']);
        expected.set(id, expired ? {state:'expired',result:null} : {state,result});
      }
    }
    await client.query(retention[0].command);
    const rows = (await client.query('select id,state,result from public.ai_analysis_requests where id=any($1::uuid[])', [[...expected.keys()]])).rows;
    assert.equal(rows.length, expected.size);
    for (const {id,state,result} of rows) assert.deepEqual({state,result}, expected.get(id));
    assert.equal((await client.query(retention[0].command)).rows[0].purge_expired_ai_output, 0);
  } finally {
    await client.query('rollback');
  }
}
