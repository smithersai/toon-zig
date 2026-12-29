import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { encode } from '@toon-format/toon';

assert.equal(process.argv.length, 3, 'Usage: node test/parity.mjs <executable>');

const values = [
  Number.MAX_SAFE_INTEGER, 2 ** 53, 2 ** 62, -(2 ** 62), 2 ** 63, -(2 ** 63), 2 ** 64,
  null, true, 0, 1.25, 'simple', 'a,b', {}, [], [1, 2, 3],
  { ok: true, count: 3, message: 'done' },
  { empty: {}, none: [], nil: null },
  { cli: { name: 'build', ok: true }, hints: ['--json', '--verbose'] },
  [{ id: 1, name: 'Alice' }, { id: 2, name: 'Bob' }],
  { commands: [{ name: 'run', description: 'run, now' }, { name: 'help', description: 'more info' }] },
  [{ a: 1, b: 2 }, { b: 3, a: 4 }],
  [{ a: 1 }, { b: 2 }],
  [{ id: 1, n: { k: 'v' } }, { id: 2, n: { k: 'w' } }],
  [true, 'x', null, 12.5], [[1, 2], [3, 4]], [1, { x: 1 }, [2, 3], false],
  { values: ['', 'null', 'true', '1', '-1.50', '1e10', '01', '-flag', 'a-b', 'x: y', ' leading', 'trailing '] },
  { '1': 'num', 'a b': 'space', 'a.b': 'dot', 'a:b': 'colon', 'hello-world': 'hyphen', 'a,b': 'comma', β: 'utf8' },
  { path: 'C:\\test\\a', text: '"hello"\n\t\r', emoji: '📌' },
  { tiny: 0.000001, smaller: 1e-7, big: 1e21 },
  { custom: { nested: { value: 'abc' } } },
  { items: [{ id: 1, tags: ['a', 'b'] }, { id: 2, tags: ['c'] }] },
  [{}, {}], { data: [{ 'a.b': 'ok', 'has space': 'yes' }] },
  { args: ['--help', '-h', '-', '+', 'a|b', '[INFO]', '{x}'] },
  { error: { code: 'INVALID_ARG', message: 'bad argument: --arg', suggestions: ['--arg=foo'] }, meta: { next: [] } },
  { a: { x: 1 }, b: { x: 2 } },
  { byId: { a: { x: 1 }, b: { x: 2 } } },
  [{ byId: { a: { x: 1 }, b: { x: 2 } } }, { ok: true }],
  [{ data: [{ id: 1 }, { id: 2 }], name: 'x' }, { other: 2 }],
  [[{ x: 1 }, { x: 2 }], [{ x: 3 }]],
  [[1], []], [[], []], [[], null, {}], [{ args: [] }, { a: 0 }], [{ data: [{ x: 1 }], count: 2 }],
  { items: [{ left: { x: 1 }, right: { x: 2 } }, { left: { x: 3 }, right: { x: 4 } }] },
  [{ val: { left: { x: 1 }, right: { x: 2 } } }],
  { status: ['#foo', '#', '+1', '1.', '.1', '000', 'yes', 'FALSE', 'n/a', 'https://t.co', '+5e3'] },
  { unicode: ['\xa0hello', 'x\xa0', '名前', 'An 🐳', '✨', '𠀀', '\ufeffok', '🚀', '\u2028abc'] },
  { controls: ['x\u0001y', 'foo\bbar', 'a\fb', '\u000b', '\u0000', '\n', '\t'] },
  { '': 'value', 'a.': '.', 'a..b': 'x', _x: 'ok', '0x1': 'x', 'foo.bar': '1.0' },
  { '#title': '#text', foo: 'Bob\\bin', 'a\nkey': 'x\n' },
  [true, '-a', '#b', '+123', '01', '0.1', 'e1', '+0.1', '0x12', 'NaN', 'inf', 'FALSE', 'TRUE', 'NULL', '{}', ':', '  '],
  [{ id: '1', ok: true }, { ok: false, id: '2' }],
  [{ a: 1, b: null }, { b: 2, a: 3 }],
  [{ a: 1, b: [] }, { a: 2, b: [] }],
  { rows: [{ data: [1, 2] }, { data: [2, 3] }] },
  [{ x: [[{ id: 1 }, { id: 2 }]], y: 1 }, { x: [1], y: 2 }],
  { x: [[[{ item: 'a' }]]] },
  [{ x: {}, y: 2 }, { x: {}, y: 3 }],
  { foo: ['--arg=hi', '-x', '---', '#comment'] },
  { name: 'a', big: 1e20, small: 1.23456789012345e-30, neg: -0, negexp: -1.20e30 },
  { emptyNested: [[], {}, [[], [1]], [[1], []]] },
  [{ field: [], other: [{ a: 1, b: 2 }, { a: 3, b: 4 }] }],
  { names: [['Mi,ko', 'Jim'], ['Ann', 'Bob']] },
];

const sample = [
  false, true, null, 0, 0.125, '', '#x', '+5', 'x y', ' -', '🚀', 'name', '\\',
  '[a]', 'x,y', '-12e+5', 'x\n', '\u0000', {}, [], [1, 2], { a: 1 }, { a: { b: 2 } },
  { x: [1, 2] }, [{ title: 'A' }, { title: 'B' }], { a: { c: 1 }, b: { c: 2 } },
];
for (const start of sample) {
  for (const end of sample) {
    values.push([start, end], [{ a: start, id: 1 }, { a: end, id: 2 }], { first: { value: start }, last: { value: end } });
  }
}

const prefixes = [' ', '.', '+', '-', 'a', 'b', '1', '0', '07', 'e2', 'e+2', 'e-2', '#', '01', '\u2000', '\ufeff'];
const endings = [
  '', ' ', '-2', '+2', '1e2', '01e0', '-', '1.2', '1e', '0', '00', '.3', '1.',
  '1.20', '1.20e02', 'e+2', 'e0', 'e+', 'e-2', '\u2000',
];
for (const prefix of prefixes) {
  for (const suffix of endings) values.push({ token: prefix + suffix });
}

const dir = mkdtempSync(join(resolve(tmpdir()), 'toon-test-'));
try {
  const path = join(dir, 'input.json');
  writeFileSync(path, JSON.stringify(values));
  const stdout = execFileSync(resolve(process.argv[2]), [path], { maxBuffer: 16 << 20 });
  const lines = new TextDecoder('utf-8', { fatal: true }).decode(stdout).split('\n');
  assert.equal(lines.pop(), '');
  assert.equal(lines.length, values.length);
  for (const [i, value] of values.entries()) {
    assert.equal(JSON.parse(lines[i]), encode(value), 'Case ' + i + ' ' + JSON.stringify(value));
  }
  console.log('Passed ' + values.length + ' comparisons with @toon-format/toon 2.3.1');
} finally {
  rmSync(dir, { recursive: true, force: true });
}
