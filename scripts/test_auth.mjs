import assert from 'node:assert/strict';
import {withAuthBackend} from './fixtures/auth_backend.mjs';
import {runFlutter} from './fixtures/http_test_tools.mjs';

const traffic = await withAuthBackend(async (config, {database}) => {
  await runFlutter('scripts/fixtures/auth_client_test.dart', config, 'LP_AUTH_CONFIG');
  const {rows} = await database.client.query(`
    select t.title, t.status, r.request->>'kind' as operation,
      r.user_id = f.owner_user_id as original_owner, r.outcome
    from public.task_instances t
    join public.children c on c.id=t.child_id
    join public.families f on f.id=c.family_id
    join public.task_command_receipts r on r.task_id=t.id
    where t.title in ('auth-relogin-scope-A','auth-relogin-scope-B')
    order by t.title,operation
  `);
  assert.deepEqual(rows, ['auth-relogin-scope-A', 'auth-relogin-scope-B'].flatMap(title =>
    ['complete', 'start'].map(operation => ({title, status:'completed', operation, original_owner:true, outcome:'applied'}))));
  console.log('PASS two independent families: four original-owner command receipts, two completed tasks');
});
assert.ok(traffic.authRequests >= 10 && traffic.restRequests >= 5 && traffic.mailCount >= 2);
