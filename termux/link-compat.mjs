// Preloaded by the dsh service (`node --import <this>`). Android only.
// Android's SELinux policy denies hard links in app storage, so link() fails with EACCES.
// The harness uses link(tmp, final) as an atomic "publish only if absent" step (session
// logs, generations, sqlite route markers). On EACCES/EPERM this falls back to: copy the
// source to a sibling temp, fsync, then renameat2(RENAME_NOREPLACE) onto the target.
// Same guarantees as link(): atomic, never overwrites (EEXIST), source left in place.
// What differs: the target is a new inode (no caller relies on sharing it).
import fs from 'node:fs'
import { createRequire, syncBuiltinESMExports } from 'node:module'
import { randomBytes } from 'node:crypto'
import { fileURLToPath } from 'node:url'
import { getSystemErrorName, getSystemErrorMessage } from 'node:util'

if (process.platform === 'android' && !globalThis.__dshTermuxLinkCompat) {
  globalThis.__dshTermuxLinkCompat = true
  const require = createRequire(import.meta.url)
  const { renameNoReplace } = require('./build/link-compat.node')
  const denied = error => error?.code === 'EACCES' || error?.code === 'EPERM'
  const asPath = p => (p instanceof URL ? fileURLToPath(p) : Buffer.isBuffer(p) ? p.toString() : String(p))
  const stageFor = dst => `${dst}.${randomBytes(6).toString('hex')}.tmp`
  const linkError = (errno, src, dst) => Object.assign(
    new Error(`${getSystemErrorName(-errno)}: ${getSystemErrorMessage(-errno)}, link '${src}' -> '${dst}'`),
    { errno: -errno, code: getSystemErrorName(-errno), syscall: 'link', path: src, dest: dst },
  )
  const commit = (stage, src, dst) => {
    const errno = renameNoReplace(stage, dst)
    if (errno !== 0) throw linkError(errno, src, dst)
  }

  function publishSync(src, dst) {
    if (fs.existsSync(dst)) throw linkError(17 /* EEXIST */, src, dst)
    const stage = stageFor(dst)
    fs.copyFileSync(src, stage, fs.constants.COPYFILE_EXCL)
    try {
      const fd = fs.openSync(stage, 'r')
      try { fs.fsyncSync(fd) } finally { fs.closeSync(fd) }
      commit(stage, src, dst)
    } catch (error) {
      try { fs.unlinkSync(stage) } catch {}
      throw error
    }
  }

  async function publish(src, dst) {
    if (fs.existsSync(dst)) throw linkError(17 /* EEXIST */, src, dst)
    const stage = stageFor(dst)
    await fs.promises.copyFile(src, stage, fs.constants.COPYFILE_EXCL)
    try {
      const handle = await fs.promises.open(stage, 'r')
      try { await handle.sync() } finally { await handle.close() }
      commit(stage, src, dst)
    } catch (error) {
      await fs.promises.rm(stage, { force: true }).catch(() => {})
      throw error
    }
  }

  const linkSync = fs.linkSync
  fs.linkSync = function (src, dst) {
    try { return linkSync(src, dst) } catch (error) {
      if (!denied(error)) throw error
      publishSync(asPath(src), asPath(dst))
    }
  }
  const linkPromise = fs.promises.link
  fs.promises.link = async function (src, dst) {
    try { return await linkPromise(src, dst) } catch (error) {
      if (!denied(error)) throw error
      await publish(asPath(src), asPath(dst))
    }
  }
  fs.link = function (src, dst, callback) {
    fs.promises.link(src, dst).then(() => callback(null), callback)
  }
  syncBuiltinESMExports()
}
