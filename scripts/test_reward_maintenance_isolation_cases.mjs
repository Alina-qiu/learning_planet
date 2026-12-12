import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import pg from 'pg';

export async function rewardMaintenanceIsolationCases({client, scalar, login, check}) {
  const families = [];
  for (const label of ['Alpha', 'Beta']) {
    const owner = randomUUID();
    await client.query('reset role');
    await client.query('insert into auth.users values($1,$2)', [owner, owner+'@example.test']);
    await login(owner);
    const family = await scalar("select public.onboard_family($1,'UTC','Kid',2::smallint)", [label]);
    const child = await scalar('select id from public.children where family_id=$1', [family]);
    await scalar("select public.set_parent_pin($1,'2468')", [family]);
    await scalar("select public.verify_parent_pin($1,'2468')", [family]);
    await scalar("select public.adjust_wallet($1,100,0,'Fixture',$2,false)", [child, randomUUID()]);
    const reward = await scalar('select public.save_reward($1,$2)', [family, {title:'Book',cost:10,stock_total:1}]);
    const version = await scalar('select version from public.rewards where id=$1', [reward]);
    families.push({family, child, reward, version, owner});
  }
  const [a,b] = families.sort((x,y) => x.family.localeCompare(y.family));
  async function reserve(house, approved) {
    await login(house.owner);
    const id = await scalar('select public.request_reward($1,$2,$3,$4)', [house.child,house.reward,randomUUID(),house.version]);
    if (approved) await scalar("select public.transition_redemption($1,'approve','Approved')", [id]);
    return id;
  }
  async function due(ids) {
    await client.query('reset role');
    await client.query("update public.redemptions set expires_at=clock_timestamp()-interval '1 hour' where id=any($1::uuid[])", [ids]);
  }
  const sweep = () => scalar('select public.run_reward_maintenance()');
  async function verify(house, id, deadlinePassed, approved) {
    const state = await scalar(`select jsonb_build_array(d.status,w.coin_balance,w.frozen_balance,
      (select count(*) from public.ledger_entries where source_id=d.id and source_type='redemption_refund'),
      (public.reward_capacity(d.reward_id,d.child_id,current_date)->>'stock_available')::int)
      from public.redemptions d join public.wallets w on w.child_id=d.child_id where d.id=$1 and d.child_id=$2`, [id,house.child]);
    assert.deepEqual(state, deadlinePassed ? ['expired',100,0,1,1] : [approved?'approved':'requested',90,10,0,0]);
  }
  const holder = new pg.Client(client.connectionParameters);
  await holder.connect();
  try {
    for (const [label, lock, parameter] of [
      ['family inventory', "select pg_advisory_xact_lock(hashtextextended('reward-family:'||$1::text,0))", a.family],
      ['wallet advisory', "select pg_advisory_xact_lock(hashtextextended('wallet:'||$1::text,0))", a.child],
      ['wallet row', 'select 1 from public.wallets where child_id=$1 for update', a.child],
      ['child row', 'select 1 from public.children where id=$1 for update', a.child],
      ['family row', 'select 1 from public.families where id=$1 for update', a.family],
      ['redemption row', 'select 1 from public.redemptions where id=$1 for update', null],
    ]) {
      await check('automatic refunds skip a busy '+label+' lock and settle both households once', async () => {
        const red = await reserve(a,true), blue = await reserve(b,false);
        await due([red,blue]);
        await holder.query('begin');
        try {
          await holder.query(lock, [parameter ?? red]);
          await client.query("set statement_timeout='2s'");
          // Other tests can have overdue requests. Check our two exact records.
          await sweep();
          await verify(a,red,false,true);
          await verify(b,blue,true,false);
        } finally {
          await holder.query('rollback');
          await client.query('reset statement_timeout');
        }
        await sweep();
        await sweep();
        await verify(a,red,true,true);
        await verify(b,blue,true,false);
      });
    }
    await check('a large household backlog leaves room for other families and competing sweeps never double-refund', async () => {
      await login(a.owner);
      const reward = await scalar('select public.save_reward($1,$2)', [a.family, {title:'Sticker',cost:1,stock_total:17}]);
      const version = await scalar('select version from public.rewards where id=$1', [reward]);
      const ids = [];
      for (let i=0; i<17; ++i) {
        ids.push(await scalar('select public.request_reward($1,$2,$3,$4)', [a.child,reward,randomUUID(),version]));
      }
      const blue = await reserve(b,true);
      await due([...ids,blue]);
      await client.query("update public.redemptions set expires_at=clock_timestamp()-interval '2 hours' where id=any($1::uuid[])", [ids]);
      await sweep();
      const expired = () => scalar("select count(*)::int from public.redemptions where id=any($1::uuid[]) and status='expired'", [ids]);
      assert.equal(await expired(),16);
      await verify(b,blue,true,true);
      await Promise.all([sweep(),holder.query('select public.run_reward_maintenance()')]);
      assert.equal(await expired(),17);
      await sweep();
      assert.equal(await scalar("select count(*)::int from public.ledger_entries where source_id=any($1::uuid[]) and source_type='redemption_refund'", [ids]),17);
      assert.deepEqual(await scalar('select jsonb_build_array(coin_balance,frozen_balance) from public.wallets where child_id=$1', [a.child]),[100,0]);
    });
  } finally {
    await holder.end();
    await login();
  }
}
