import {randomBytes, randomUUID} from 'node:crypto';
import {lstat, mkdir, readFile, readdir, realpath, rename, writeFile} from 'node:fs/promises';
import {basename, dirname, join, resolve} from 'node:path';
import {signedJwt} from './http_test_tools.mjs';

export const initializingTrialDatabase = 'Initializing the trial database.\n';
const daySeconds = 86400;
const profileExpiresAt = credentials => credentials.createdAt + 3650 * daySeconds;

export function localAnonKey(credentials) {
  return signedJwt(credentials.secret, {role: 'anon', iat: credentials.createdAt, exp: profileExpiresAt(credentials)});
}

export function localSessionKeys(credentials, keepData) {
  validateLocalCredentials(credentials);
  const now = Math.floor(Date.now() / 1000);
  const expiresAt = keepData ? profileExpiresAt(credentials) : Math.min(now + daySeconds, profileExpiresAt(credentials));
  return {anon: localAnonKey(credentials), expiresAt,
    service: signedJwt(credentials.secret, {role: 'service_role', iat: now, exp: expiresAt})};
}

async function statIfPresent(path) {
  try { return await lstat(path); }
  catch (error) { if (error.code === 'ENOENT') return null; throw error; }
}

// Read only recognized first-start files. A full identity in the pending file
// means PostgreSQL finished bootstrapping but the final rename did not finish.
export async function readPendingTrialMarker(database) {
  const directory = await statIfPresent(database);
  if (!directory) return;
  if (!directory.isDirectory()) throw new Error('Invalid local trial database directory');
  const entries = await readdir(database, {withFileTypes: true});
  const pending = 'initializing-cluster';
  if (entries.some(entry => entry.name === 'learning-planet-cluster.json') ||
      !entries.some(entry => entry.name === pending)) return;
  const expectedFile = new Set([pending, 'postgres.log', 'initdb-password']);
  const recognized = entries.every(entry => entry.name === 'data' ? entry.isDirectory() :
    entry.isFile() && expectedFile.has(entry.name));
  const unrecognized = () => new Error('Unrecognized first trial initialization. Its files were preserved.');
  if (!recognized) throw unrecognized();
  const contents = await readFile(join(database, pending), 'utf8');
  if (contents !== initializingTrialDatabase) {
    let record;
    try { record = JSON.parse(contents); } catch { throw unrecognized(); }
    const fields = ['format', 'major', 'engine', 'platform', 'arch', 'auth', 'storage', 'systemIdentifier'];
    if (record?.format !== 1 || typeof record.systemIdentifier !== 'string' ||
        !/^\d+$/.test(record.systemIdentifier) || Object.keys(record).length !== fields.length ||
        !fields.every(field => Object.hasOwn(record, field))) {
      throw unrecognized();
    }
  }
  const data = join(database, 'data');
  if (await statIfPresent(join(data, 'postmaster.pid'))) {
    throw new Error('The unfinished trial database has a PostgreSQL process lock. Its files were preserved.');
  }
  if (entries.some(entry => entry.name === 'data') && (await readdir(data)).length) {
    const version = join(data, 'PG_VERSION'), globalDirectory = join(data, 'global');
    if (!(await statIfPresent(version))?.isFile() || !/^\d+\s*$/.test(await readFile(version, 'utf8')) ||
        !(await statIfPresent(globalDirectory))?.isDirectory() ||
        !(await statIfPresent(join(globalDirectory, 'pg_control')))?.isFile()) {
      throw new Error('Unrecognized unfinished PostgreSQL data. Its files were preserved.');
    }
  }
  return contents;
}

// The caller holds the loopback service port and has verified an unpublished profile.
async function preserveInterruptedDatabase(trialRoot) {
  const root = await realpath(trialRoot), database = join(root, 'database');
  if (await readPendingTrialMarker(database) !== initializingTrialDatabase) return;
  const archive = join(root, 'database-interrupted-' + randomUUID());
  await rename(database, archive);
  console.log('Previous first trial initialization retained in ' + basename(archive));
}

async function readJson(path) {
  try { return JSON.parse(await readFile(path, 'utf8')); }
  catch (error) {
    if (error.code === 'ENOENT') return null;
    throw error;
  }
}

export function validateLocalCredentials(value) {
  const now = Math.floor(Date.now() / 1000);
  if (!value || typeof value.secret !== 'string' || !/^[a-zA-Z0-9_-]{64}$/.test(value.secret)
    || !Number.isSafeInteger(value.createdAt) || value.createdAt < 1577836800
    || value.createdAt > now + 60 || profileExpiresAt(value) <= now) {
    throw new Error('Invalid or expired local signing credentials. Restore the original file for this debug APK.');
  }
  return value;
}

function newCredentials() {
  return {secret: randomBytes(48).toString('base64url'), createdAt: Math.floor(Date.now() / 1000)};
}

async function createJson(path, value) {
  await writeFile(path, JSON.stringify(value) + '\n', {mode: 0o600, flag: 'wx'});
}

// Called only after the loopback gateway has acquired its exclusive port. The
// trial is outside Flutter's generated files so flutter clean preserves it.
export async function openLocalTrial(trialRoot, generatedDirectory, keepData, {explicitDirectory = false} = {}) {
  if (keepData && explicitDirectory) {
    const absolute = resolve(trialRoot);
    trialRoot = join(await realpath(dirname(absolute)),basename(absolute));
  }
  const cachedPath = join(generatedDirectory, 'credentials.json');
  const profilePath = join(trialRoot, 'profile.json');
  const cached = await readJson(cachedPath);
  if (cached) validateLocalCredentials(cached);
  if (!keepData && cached) return {credentials: cached};

  let fresh = false;
  if (keepData) {
    try { await mkdir(trialRoot, {mode: 0o700}); fresh = true; }
    catch (error) { if (error.code !== 'EEXIST') throw error; }
  }
  const directory = await statIfPresent(trialRoot);
  if (directory && !directory.isDirectory()) throw new Error('Invalid local trial directory');
  if (keepData && explicitDirectory && directory && !fresh) {
    for (const name of ['profile.json','database','storage','storage/objects','storage/storage.json']) {
      if ((await statIfPresent(join(trialRoot,name)))?.isSymbolicLink()) {
        throw new Error('Linked local trial files or directories are not supported');
      }
    }
  }
  const profile = await readJson(profilePath);
  if (profile && (profile.version !== 1 || typeof profile.ready !== 'boolean')) {
    throw new Error('Unsupported local trial profile. Its data was preserved.');
  }
  if (directory && !fresh && !profile) {
    throw new Error('Unrecognized local trial directory. Restore the original profile before restarting.');
  }
  const saved = profile ? validateLocalCredentials(profile.credentials) : null;
  if (cached && saved && (cached.secret !== saved.secret || cached.createdAt !== saved.createdAt)) {
    throw new Error('The local trial and debug APK signing configuration differ. Both configurations were preserved.');
  }
  const credentials = saved ?? cached ?? newCredentials();
  if (fresh) await createJson(profilePath, {version: 1, ready: false, credentials});
  if (!cached) await createJson(cachedPath, credentials);
  if (!keepData) return {credentials};
  if (profile?.ready === false) await preserveInterruptedDatabase(trialRoot);

  return {
    credentials,
    database: join(trialRoot, 'database'),
    storage: join(trialRoot, 'storage'),
    requireExisting: profile?.ready === true,
    async markReady() {
      if (profile?.ready) return;
      const temporary = join(trialRoot, 'profile-' + randomUUID() + '.tmp');
      await createJson(temporary, {version: 1, ready: true, credentials});
      await rename(temporary, profilePath);
    },
  };
}
