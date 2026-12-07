// Gate: the android flock binding locks, reports contention as EAGAIN/EWOULDBLOCK, and releases.
import { open } from 'node:fs/promises'
import { mkdtempSync } from 'node:fs'
import { join } from 'node:path'
import assert from 'node:assert/strict'
const { tryLockExclusive } = await import(process.argv[2])
const f = join(mkdtempSync(join(process.env.TMPDIR, 'flock-gate-')), 'lock')
const a = await open(f, 'w'); await tryLockExclusive(a.fd)
const b = await open(f, 'w')
await assert.rejects(tryLockExclusive(b.fd), e => e.code === 'EAGAIN' || e.code === 'EWOULDBLOCK')
await a.close(); await tryLockExclusive(b.fd); await b.close()
console.log('flock: lock / contention / release ok')
