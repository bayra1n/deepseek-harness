// Gate: link() publishes atomically without overwriting even though Android denies hard links.
import { link } from 'node:fs/promises'
import fs from 'node:fs'
import { join } from 'node:path'
import assert from 'node:assert/strict'
const d = fs.mkdtempSync(join(process.env.TMPDIR, 'link-gate-'))
fs.writeFileSync(`${d}/src`, 'payload'); fs.writeFileSync(`${d}/src2`, 'other')
await link(`${d}/src`, `${d}/dst`)
assert.equal(fs.readFileSync(`${d}/dst`, 'utf8'), 'payload'); assert.ok(fs.existsSync(`${d}/src`))
await assert.rejects(link(`${d}/src2`, `${d}/dst`), e => e.code === 'EEXIST')
assert.equal(fs.readFileSync(`${d}/dst`, 'utf8'), 'payload')
fs.linkSync(`${d}/src2`, `${d}/dst2`); assert.throws(() => fs.linkSync(`${d}/src`, `${d}/dst2`), e => e.code === 'EEXIST')
assert.deepEqual(fs.readdirSync(d).filter(n => n.endsWith('.tmp')), [])
fs.rmSync(d, { recursive: true })
console.log('link-compat: publish / EEXIST / no overwrite / no leftovers ok')
