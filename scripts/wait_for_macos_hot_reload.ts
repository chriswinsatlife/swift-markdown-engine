#!/usr/bin/env bun
import fs from 'node:fs'
import path from 'node:path'
import { parseArgs } from 'node:util'

const { values } = parseArgs({
  options: {
    'event-log': { type: 'string' },
    'console-log': { type: 'string' },
    'written-after': { type: 'string' },
    timeout: { type: 'string', default: '60' },
    file: { type: 'string', multiple: true },
  },
})

const eventLog = values['event-log']
const consoleLog = values['console-log']
const writtenAfter = Number(values['written-after'])
const timeoutMilliseconds = Number(values.timeout) * 1000
const files = values.file ?? []
if (!eventLog || !consoleLog || !Number.isFinite(writtenAfter) ||
    !Number.isFinite(timeoutMilliseconds) || timeoutMilliseconds <= 0 || files.length === 0) {
  console.error('usage: wait_for_macos_hot_reload.ts --event-log <path> --console-log <path> --written-after <epoch seconds> [--timeout <seconds>] --file <source path>...')
  process.exit(2)
}

const basenames = files.map(file => path.basename(file))
if (new Set(basenames).size !== basenames.length) {
  console.error('Duplicate basenames cannot be distinguished in InjectionLite events. Rebuild the app or reload one file per save.')
  process.exit(2)
}

const readLines = (file: string) => (fs.existsSync(file) ? fs.readFileSync(file, 'utf8').split('\n').filter(Boolean) : [])

type CompilationEvent = { time: number; file: string; event: string; milliseconds?: number }

const parseEvent = (line: string): CompilationEvent | null => {
  try {
    const event: unknown = JSON.parse(line)
    if (typeof event !== 'object' || event === null ||
        !('time' in event) || typeof event.time !== 'number' ||
        !('file' in event) || typeof event.file !== 'string' ||
        !('event' in event) || typeof event.event !== 'string') return null
    return {
      time: event.time, file: event.file, event: event.event,
      ...('milliseconds' in event && typeof event.milliseconds === 'number' ? { milliseconds: event.milliseconds } : {}),
    }
  } catch { return null }
}

const compilationEvents = () => readLines(eventLog)
  .map(parseEvent)
  .filter((event): event is CompilationEvent => event !== null)

const outcomeOf = (events: CompilationEvent[], fileName: string) => {
  const terminal = events.filter(event => event.time >= writtenAfter && event.file === fileName && (event.event === 'reloaded' || event.event === 'failed'))
  return terminal.at(-1) ?? null
}

const compilerErrorsFor = (fileName: string) => {
  const lines = readLines(consoleLog)
  const failureStart = lines.findLastIndex(line => line.includes('Compilation failed'))
  if (failureStart < 0) return []
  return lines.slice(failureStart).filter(line => /:\d+:\d+: error: /.test(line) && line.includes(fileName)).slice(0, 20)
}

const replacementFor = (events: CompilationEvent[], outcome: CompilationEvent) => {
  const attemptIndex = events.slice(0, events.indexOf(outcome) + 1)
    .filter(event => event.event === 'compiling').length - 1
  const lines = readLines(consoleLog)
  const starts = lines.flatMap((line, index) => {
    const fileName = line.match(/\[([^\]]+)\] Recompiling/)?.[1]
    return fileName === undefined ? [] : [{ fileName, index }]
  })
  const start = starts[attemptIndex]
  if (!start || start.fileName !== outcome.file) return null
  const completion = lines.slice(start.index, starts[attemptIndex + 1]?.index)
    .findLast(line => line.includes('Hot reload complete'))
  const replacements = completion?.match(/Rebound (\d+) symbols, classes \[([^\]]*)\]/)
  if (!completion || !replacements) return null
  return {
    applied: Number(replacements[1]) > 0 || replacements[2]?.trim() !== '',
    console: completion,
  }
}

const startedAt = Date.now()
const pending = new Map(files.map(file => [file, path.basename(file)]))
const results = []

while (pending.size > 0 && Date.now() - startedAt < timeoutMilliseconds) {
  const events = compilationEvents()
  for (const [file, fileName] of pending) {
    const outcome = outcomeOf(events, fileName)
    if (!outcome) continue
    const replacement = outcome.event === 'reloaded' ? replacementFor(events, outcome) : null
    if (outcome.event === 'reloaded' && !replacement) continue
    pending.delete(file)
    const secondsAfterWrite = Math.round((outcome.time - writtenAfter) * 1000) / 1000
    if (outcome.event === 'reloaded') {
      results.push({ result: replacement?.applied ? 'reloaded' : 'unapplied', file, secondsAfterWrite, milliseconds: outcome.milliseconds, replacement: replacement?.console })
    } else {
      results.push({ result: 'failed', file, secondsAfterWrite, errors: compilerErrorsFor(fileName) })
    }
  }
  if (pending.size > 0) await new Promise(resolve => setTimeout(resolve, 100))
}

for (const [file, fileName] of pending) {
  const mentions = readLines(consoleLog).filter(line => line.includes(fileName)).slice(-5)
  results.push({
    result: 'timeout',
    file,
    hint: 'No compilation failure or confirmed symbol or class replacement was found for this file. Confirm the hot reload session is running (macos_hot_reload.sh launch), that the file is compiled into the development app or a linked package, and read the console log for InjectionLite messages.',
    consoleLog,
    recentConsoleLines: mentions,
  })
}

for (const result of results) console.log(JSON.stringify(result))
process.exit(results.some(result => result.result === 'failed') ? 1 : results.some(result => result.result === 'timeout' || result.result === 'unapplied') ? 2 : 0)
