// Seeded T-SQL predicate partitioning and count checks against both targets.
import { mkdir, mkdtemp, rename, rm, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import { isDeepStrictEqual, parseArgs } from 'node:util'
import { corpusDir, harnessDir, useUtcTimeZone } from './env.mjs'
import { caseHash, parseSqlCase } from './corpus.mjs'
import { emulatorTarget, oracleTarget, runCase, toExpected } from './runner.mjs'
import { compareCase } from './compare.mjs'
import { writeJson } from './json.mjs'

function* predicates(seed, count) {
  function pick(items) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0
    return items[Math.floor(seed / 2 ** 32 * items.length)]
  }
  const atoms = ['a.n IS NULL', 'a.n = b.n', 'a.n <> 0', 'b.id IS NULL',
    'a.n BETWEEN -1 AND 1', 'a.n IN (0, 2, NULL)', 'a.id % 2 = 0', 'COALESCE(a.n, 1) < b.n',
    'b.n NOT IN (SELECT c.n FROM t AS c WHERE c.id < a.id)',
    'EXISTS (SELECT 1 FROM t AS c WHERE c.n = a.n AND c.id <> a.id)',
    '(SELECT MAX(c.n) FROM t AS c WHERE c.id < b.id) >= a.n']
  function expression(depth) {
    if (!depth || pick([true, false, false, false])) return pick(atoms)
    const left = expression(depth - 1)
    if (pick([true, false, false, false])) return 'NOT (' + left + ')'
    return '(' + left + pick([' AND ', ' OR ']) + expression(depth - 1) + ')'
  }
  const seen = new Set()
  while (seen.size < count) {
    const p = expression(3)
    if (seen.has(p)) continue
    seen.add(p)
    yield p
  }
}

function caseText(p, indexed) {
  const from = ' FROM t AS a LEFT JOIN t AS b ON a.n = b.n'
  const select = 'SELECT a.id AS x, b.id AS y' + from
  const order = ' ORDER BY a.id, b.id;'
  return [
    'CREATE TABLE t(id int PRIMARY KEY, n int NULL);',
    'INSERT INTO t VALUES (1,NULL),(2,-1),(3,0),(4,0),(5,1),(6,2),(7,NULL),(8,3);',
    ...(indexed ? ['CREATE INDEX ix_n ON t(n);'] : []),
    '-- @step batch',
    select + order,
    select + ' WHERE ' + p + order,
    select + ' WHERE NOT (' + p + ')' + order,
    select + ' WHERE CASE WHEN ' + p + ' THEN 1 WHEN NOT (' + p + ') THEN 0 ELSE 2 END = 2' + order,
    'SELECT COALESCE(SUM(q.hit),0) AS n FROM (SELECT CASE WHEN ' + p + ' THEN 1 ELSE 0 END AS hit' + from + ') AS q;',
    '',
  ].join('\n')
}

function validateOracle(sets) {
  if (sets.length !== 5) throw new Error('SQL Server returned an unexpected result-set count')
  const [all, yes, no, unknown, count] = sets.map(s => s.rows)
  const keys = rows => JSON.stringify(rows.map(row => JSON.stringify(row)).sort())
  if (keys(all) !== keys([...yes, ...no, ...unknown]) || yes.length !== count[0][0]) {
    throw new Error('SQL Server did not satisfy the partition or count identity')
  }
}

// Read-only predicates share one fixture per group. Recheck a finding alone
// before saving it, so a corpus file has no dependency on preceding queries.
async function check(cases, oracle, emulator, resultsOnly) {
  const steps = [cases[0].steps[0], ...cases.map(c => c.steps[1])]
  const group = { steps }
  const reference = await runCase(oracle, group)
  const { expected, error } = toExpected(group, reference)
  if (error) throw new Error(error)
  for (const step of [...expected.steps, expected.reuse]) {
    if (step.errors.length) throw new Error('SQL Server error: ' + step.errors[0].message)
  }
  const actual = await runCase(emulator, group)
  const execution = toExpected(group, actual)
  if (execution.error) throw new Error(execution.error)
  for (const [i, candidate] of cases.entries()) {
    const single = result => ({
      case: caseHash(candidate.steps),
      steps: [result.steps[0], result.steps[i + 1]],
      reuse: result.reuse,
    })
    const full = single(expected)
    validateOracle(full.steps[1].sets)
    const contract = resultsOnly
      ? { ...full, steps: full.steps.map(({ errors, sets }) => ({ errors, sets })) }
      : full
    const difference = compareCase(single(actual), contract)
    if (difference) return { candidate, difference, expected: full }
  }
  return null
}

async function save(sql, server, expected) {
  const parent = join(corpusDir, 'predicate-check')
  const dest = join(parent, expected.case)
  await mkdir(parent, { recursive: true })
  const stage = await mkdtemp(join(harnessDir, '.predicate-capture-'))
  try {
    await writeFile(join(stage, 'predicate.sql'), sql)
    await writeJson(join(stage, 'predicate.expected.json'), { server, ...expected })
    try { await rename(stage, dest) }
    catch (e) { if (!['EEXIST', 'ENOTEMPTY'].includes(e.code)) throw e }
  } finally { await rm(stage, { recursive: true, force: true }) }
  return dest
}

function integer(value, max, min) {
  if (!/^\d+$/.test(value) || Number(value) < min || Number(value) > max) {
    throw new Error('Expected integer in range ' + min + '..' + max + ', got ' + value)
  }
  return Number(value)
}

useUtcTimeZone()
const { values } = parseArgs({ options: {
  seed: { type: 'string', default: '347' }, cases: { type: 'string', default: '128' },
  'results-only': { type: 'boolean', default: false },
} })
const seed = integer(values.seed, 0xffffffff, 0)
const count = integer(values.cases, 4096, 1)
const oracle = await oracleTarget()
const emulator = await emulatorTarget({ isolation: 'database' })
let completed = 0
try {
  console.log('SQL Server %s, seed %d, %d unique predicates', oracle.server.version, seed, count)
  const expressions = [...predicates(seed, count)]
  for (let start = 0; start < count; start += 16) {
    for (const indexed of [false, true]) {
      const cases = expressions.slice(start, start + 16).map(predicate => {
        const sql = caseText(predicate, indexed)
        return { sql, steps: parseSqlCase(sql), predicate }
      })
      const finding = await check(cases, oracle, emulator, values['results-only'])
      if (finding) {
        const { candidate, difference, expected } = finding
        console.error({ seed, indexed, predicate: candidate.predicate, difference })
        const repeat = await check([candidate], oracle, emulator, values['results-only'])
        if (!repeat || !isDeepStrictEqual(difference, repeat.difference) ||
            compareCase(repeat.expected, expected)) throw new Error('Difference did not reproduce in isolation')
        const path = await save(candidate.sql, oracle.server, repeat.expected)
        throw new Error('Confirmed difference. Corpus case: ' + path)
      }
      completed += cases.length
    }
  }
  console.log('%d predicate/index combinations matched SQL Server, including partition and count checks', completed)
} finally { await emulator.stop?.() }
