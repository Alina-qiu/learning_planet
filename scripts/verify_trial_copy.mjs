import {createHash} from 'node:crypto';
import {createReadStream, realpathSync} from 'node:fs';
import {lstat, readFile, readdir, realpath} from 'node:fs/promises';
import {isAbsolute, join, relative, sep} from 'node:path';
import {pathToFileURL} from 'node:url';
import {isDeepStrictEqual} from 'node:util';

// Compare a stopped source and its copy before either directory is reopened.
// Process one file per tree at a time, including PostgreSQL and MinIO dotfiles.
async function listEntries(root, folder = '', result = new Map()) {
  for (const base of await readdir(join(root, folder))) {
    const name = join(folder, base);
    const item = await lstat(join(root, name), {bigint: true});
    if (!item.isFile() && !item.isDirectory()) throw new Error(`目录含有链接或特殊文件：${name}`);
    result.set(name, {file: item.isFile(), size: item.size, mtime: item.mtimeNs, ctime: item.ctimeNs, inode: item.ino});
    if (item.isDirectory()) await listEntries(root, name, result);
  }
  return result;
}

async function requireStoppedTrial(root) {
  const pidFile = join(root, 'database', 'data', 'postmaster.pid');
  if (await lstat(pidFile).catch(error => { if (error.code !== 'ENOENT') throw error; })) {
    throw new Error('请先正常停止源目录和副本上的本机服务，再比较两个目录。');
  }
  const profileText = await readFile(join(root, 'profile.json'), 'utf8');
  let profile;
  try { profile = JSON.parse(profileText); }
  catch { throw new Error('家庭服务配置无法读取，请检查源目录和副本。'); }
  if (profile?.version !== 1 || profile.ready !== true) throw new Error('目录尚未完成家庭服务初始化。');
  for (const file of ['database/learning-planet-cluster.json', 'database/data/PG_VERSION', 'storage/storage.json', 'storage/objects/.minio.sys/format.json']) {
    if (!(await lstat(join(root, file))).isFile()) throw new Error(`缺少试用数据文件：${file}`);
  }
}

async function sha256(file) {
  const hash = createHash('sha256');
  for await (const chunk of createReadStream(file)) hash.update(chunk);
  return hash.digest('hex');
}

export async function verifyTrialCopy(source, copy) {
  const [original, duplicate] = await Promise.all([realpath(source), realpath(copy)]);
  for (const path of [relative(original, duplicate), relative(duplicate, original)]) {
    if (!isAbsolute(path) && path !== '..' && !path.startsWith('..' + sep)) {
      throw new Error('请选择两个独立目录，源目录与副本不能相同或互相包含。');
    }
  }
  const [sourceEntries, copyEntries] = await Promise.all([listEntries(original), listEntries(duplicate)]);
  await Promise.all([requireStoppedTrial(original), requireStoppedTrial(duplicate)]);
  for (const name of copyEntries.keys()) {
    if (!sourceEntries.has(name)) throw new Error(`副本多出条目：${name}`);
  }
  let files = 0;
  for (const [name, entry] of sourceEntries) {
    if (copyEntries.get(name)?.file !== entry.file) throw new Error(`副本缺少条目或类型不同：${name}`);
    if (entry.file) {
      const [a, b] = await Promise.all([sha256(join(original, name)), sha256(join(duplicate, name))]);
      if (a !== b) throw new Error(`副本文件内容不同：${name}`);
      files++;
    }
  }
  await Promise.all([requireStoppedTrial(original), requireStoppedTrial(duplicate)]);
  const [sourceAfter, copyAfter] = await Promise.all([listEntries(original), listEntries(duplicate)]);
  if (!isDeepStrictEqual(sourceAfter, sourceEntries) || !isDeepStrictEqual(copyAfter, copyEntries)) {
    throw new Error('核验期间目录已发生更改。请正常停机，重新复制后核验。');
  }
  return files;
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  try {
    if (process.argv.length !== 4) throw new Error('用法：node scripts/verify_trial_copy.mjs <已停机的源目录> <副本目录>');
    console.log(`两个目录一致，共逐字节校验了 ${await verifyTrialCopy(...process.argv.slice(2))} 个文件。`);
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
