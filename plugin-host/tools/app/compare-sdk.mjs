#!/usr/bin/env node
// Check tmux2-app's transcript parser against the Agent SDK's. Run after a
// Claude Code update: a format change shows here before it shows on the phone.
//   npm pack @anthropic-ai/claude-agent-sdk && tar xzf *.tgz
//   node compare-sdk.mjs <tmux2-app> <package/sdk.mjs> [newest-n]
// The SDK stops at the last compaction and the phone keeps the whole
// conversation, so only messages from the SDK's first one on are compared.
// Task notifications are excluded: the SDK rebuilds them from queue records,
// they are harness chatter and the phone does not show them.
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { pathToFileURL } from 'node:url'

const [app, sdkPath, count] = process.argv.slice(2)
const { getSessionMessages } = await import(pathToFileURL(path.resolve(sdkPath)).href)
const root = path.join(os.homedir(), '.claude/projects')
const files = fs.readdirSync(root).flatMap((d) => {
  const dir = path.join(root, d)
  if (!fs.statSync(dir).isDirectory()) return []
  return fs.readdirSync(dir).filter((f) => f.endsWith('.jsonl')).map((f) => path.join(dir, f))
})
files.sort((a, b) => fs.statSync(b).mtimeMs - fs.statSync(a).mtimeMs)

const text = (m) => {
  const c = m.message?.content
  if (typeof c === 'string') return c
  return c?.find?.((b) => b.type === 'text' && b.text)?.text
}
let compared = 0
const bad = []
for (const file of files.slice(0, Number(count) || 100)) {
  const raw = fs.readFileSync(file, 'utf8')
  const cwd = raw.match(/"cwd":"([^"]+)"/)?.[1]
  const sdk = await getSessionMessages(path.basename(file, '.jsonl'), { dir: cwd }).catch(() => [])
  if (!sdk.length) continue
  compared++
  const items = JSON.parse(execFileSync(app, ['--items', file], { maxBuffer: 1 << 30 }))
  const seen = new Set(items.filter((i) => !i.key.startsWith('toolu')).map((i) => i.key.split(':')[0]))
  const order = new Map([...raw.matchAll(/"uuid":"([^"]+)"/g)].map((m, i) => [m[1], i]))
  const start = order.get(sdk[0].uuid) ?? 0
  const ids = new Set(sdk.map((m) => m.uuid))
  const missing = sdk.filter((m) => text(m) && !seen.has(m.uuid) && !text(m).startsWith('<task-notification>'))
  const extra = [...seen].filter((u) => !ids.has(u) && (order.get(u) ?? 0) > start)
  if (missing.length || extra.length) {
    bad.push({ file: path.basename(file).slice(0, 8), missing: missing.length, extra: extra.length,
      sample: JSON.stringify(missing[0]?.message?.content ?? extra[0]).slice(0, 120) })
  }
}
console.log(JSON.stringify({ compared, differing: bad.length, bad: bad.slice(0, 12) }, null, 1))
process.exitCode = bad.length ? 1 : 0
