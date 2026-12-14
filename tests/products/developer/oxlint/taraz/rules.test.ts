import { ok } from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempDisposableSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { Record, Schema } from 'effect';
import plugin from 'oxlint-plugin-taraz';
import { RuleTester } from 'oxlint/plugins-dev';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CASES: Record.ReadonlyRecord<
    string,
    {
        readonly valid: readonly string[];
        readonly invalid: readonly (Pick<RuleTester.InvalidTestCase, 'code' | 'options'> & { readonly errors: readonly (readonly [messageId: string, line: number, suggestions?: RuleTester.ErrorSuggestion[] | null])[]; readonly output?: string })[];
    }
> = {
    'no-aliased-binding': {
        valid: [
            `import { delete as remove } from 'x'; const { 'data-id': id } = node; export { remove, id };`,
            `import { join } from 'a'; import { join as joinText } from 'b'; export { join, joinText };`,
            `const { a: omitted, ...rest } = source; export { rest };`,
            `const read = (a) => { const { a: own } = other; return a === own; };`,
            `type Target = State; const Target = make(State); type Names = keyof typeof table; type Listed = Set<string>;`,
            `import { port } from 'x'; if (port !== null) { const own = port; run(() => own.close()); }`,
            `import { Effect } from 'effect'; const operation = Effect.map; export const compose = (Effect) => operation(Effect);`,
            `const Effect = { get map() { return change(); } }; const operation = Effect.map; use(operation);`,
            `import { Effect } from 'effect'; export const make = () => Effect.sync(() => connect());`,
            `import { Effect } from 'effect'; const operation = Effect.map<Result>; use(operation);`,
            `import { current } from 'host'; const snapshot = current; host.advance(); export const read = () => snapshot;`,
            `const item = 1; const snapshot = item; export const read = (item) => snapshot + item;`,
            `const { id: prior } = record; export const read = (id) => prior === id;`,
            `const indirect = eval; export const run = (text) => indirect(text);`,
            `import { mode as active } from 'x'; function read(mode) { return active === mode; }`,
            `import { mode as active } from 'x'; export const read = () => [mode, active];`,
            `import { render as renderSdk } from 'host'; export const render = (page) => renderSdk(page);`,
            `import { read as fileRead } from 'host'; declare function read(id: number): string; export const both = [fileRead, read];`,
            `type Alias = Registry.Item; function read<Registry>(item: Alias) { return item; }`,
            `type Alias<T extends string = string> = Box<T>; type Swapped<A, B> = Pair<B, A>;`,
            `type Value<T> = T; type Tag = 'ready'; type Rec = List<Rec>;`,
            `export { alias as next } from 'y';`,
        ],
        invalid: [
            {
                code: `import { a as b } from 'x';\nconst { left: first } = pair;\nconst c = first;\nexport { c as d };`,
                output: `import { a } from 'x';\nconst { left } = pair;\nconst c = left;\nexport { c as d };`,
                errors: [
                    ['aliased', 1],
                    ['aliased', 2],
                    ['aliased', 3],
                    ['aliased', 4],
                ],
            },
            { code: `type Requirements = Registry.Service;\ntype Own<A> = Registry.Entry;`, output: `type Own<A> = Registry.Entry;`, errors: [['aliased', 1]] },
            { code: `import { Effect } from 'effect';\nconst operation = Effect.map; compose(operation, operation);`, output: `import { Effect } from 'effect';\n compose(Effect.map, Effect.map);`, errors: [['aliased', 2]] },
            { code: `import * as FX from 'effect/Effect';\nconst operation = FX['map']; compose(operation, operation);`, output: `import * as FX from 'effect/Effect';\n compose(FX['map'], FX['map']);`, errors: [['aliased', 2]] },
            { code: `import { Array } from 'effect';\nconst mapper = Array.map; compose(mapper, mapper);`, output: `import { Array } from 'effect';\n compose(Array.map, Array.map);`, errors: [['aliased', 2]] },
            { code: `const { ['left']: first } = pair;\nuse(first);`, output: `const { left } = pair;\nuse(left);`, errors: [['aliased', 1]] },
            { code: `type Alias<A, B> = (Registry.Entry<A, B>);\nuse<Alias<number, string>>();`, errors: [['aliased', 1]] },
            { code: `type Name = string;\nuse<Name>();`, output: `use<string>();`, errors: [['aliased', 1]] },
            { code: `type Alias = import('pkg').Exported;\nuse<Alias>();`, output: `use<import('pkg').Exported>();`, errors: [['aliased', 1]] },
            { code: `import Alias = Registry.Exported;\nuse<Alias>();`, output: `use<Registry.Exported>();`, errors: [['aliased', 1]] },
            { code: `import { it as base } from 'testing';\nconst it = base.extend(Workspace);\nit('renders', check);`, errors: [['collision', 1]] },
        ],
    },
    'no-packed-binding': {
        valid: [
            `const [head, ...tail] = list;`,
            `const [a, b] = [...left, ...right];`,
            `const [a, b] = yield$(run);`,
            `const [first, ...rest] = [head, second, third];`,
            `const [{ id }, text = defaultText] = [record, raw];`,
            `const [tag, row] = ['start', read()] satisfies Request;`,
            `const { count, read } = { count: 0, read() { return this.count; } };`,
            `const { a, ...rest } = { a: 1, b: 2 };`,
            `const { a, b } = { a: 1, b: 2 } satisfies Pair;`,
            `const { a, b } = { __proto__: model, a: 1, b: 2 };`,
        ],
        invalid: [
            { code: `const [a, b] = [1, two()] as const;`, errors: [['packed', 1, [{ messageId: 'packed', output: `const a = 1;\nconst b = two();` }]]] },
            { code: `const read = () => first;\nconst [first, second] = [1, read()];`, errors: [['packed', 2, [{ messageId: 'packed', output: `const read = () => first;\nconst first = 1;\nconst second = read();` }]]] },
            { code: `const [name] = [reader.text(), reader.text()];`, errors: [['dropped', 1]] },
            { code: `const { path: name, size } = { path: readPath(), size: readSize() } as const;`, errors: [['packed', 1, [{ messageId: 'packed', output: `const name = readPath();\nconst size = readSize();` }]]] },
            { code: `const { size } = { path: readPath(), size: readSize() };`, errors: [['dropped', 1]] },
        ],
    },
    'no-single-use-declaration': {
        valid: [
            `const LIMIT = 3; export const a = LIMIT; export const b = LIMIT;`,
            `const pattern = /x/u; export const test = (text: string) => pattern.test(text);`,
            `interface Tree { readonly next: Tree } export const a = 1;`,
            `interface OfValue extends Lambda { readonly Out: this['In'] } export const a = f<OfValue>();`,
            `function get(key: string): string; function get(key: unknown) { return key; } export const a = get('x');`,
            `const LIMIT = 3; export const a = (n: number) => n > LIMIT;`,
            `type Box<A> = { readonly value: A }; export const a = (x: Box<number>, y: Box<string>) => [x, y];`,
            `type Tree<A> = { readonly value: A; readonly next: readonly Tree<A>[] }; export const a = (t: Tree<number>) => t;`,
            `export type Box<A> = { readonly value: A }; export const a = (b: Box<number>) => b;`,
            `const KEYS = ['a', 'b'] as const; export const has = (k: string) => KEYS.includes(k);`,
            `const TAGS = new Set(['a', 'b']); export const has = (k: string) => TAGS.has(k);`,
            `import { Schema } from 'effect'; const Mode = Schema.Literals(['a', 'b']); export const make = <A>(x: A) => Schema.Struct({ mode: Mode, x });`,
            `import { Schema } from 'effect'; const Leaf = Schema.Struct({ x: Schema.Number }); export const Root = Schema.Struct({ leaf: Leaf });`,
            `import { Schema } from 'effect'; const HUES = ['a', 'b'] as const satisfies readonly string[]; export const Hue = Schema.Literals(HUES);`,
            `const KEYS = ['a', 'b'] as const; export type Key = (typeof KEYS)[number];`,
            `const TABLE = [['a', 1], ['b', 2]] as const; it.each(TABLE)('%s', (k, v) => expect(k).toBeTruthy());`,
            `const ROWS = [{ input: 'a' }] as const; test.for(ROWS)('case', ({ input }) => expect(input).toBe('a'));`,
            `interface Case { readonly value: string } export type { Case }; export const read = (input: Case) => input.value;`,
            `interface Base<A> { readonly value: A } export interface Case extends Base<string> { readonly tag: 'owned' }`,
            `interface Base { readonly value: string } export class Model implements Base { readonly value = 'set'; }`,
            `type Key = { readonly current: typeof token }; const token = Symbol(); export const hold = (token: string, key: Key) => key;`,
            `export const run = (token: number) => { type Key = { readonly current: typeof token }; return (token: string, key: Key) => key; };`,
        ],
        invalid: [
            {
                code: `const LABEL = 'x';\nconst twice = (n: number) => n * 2;\ntype Size = { readonly width: number };\nexport const a = (size: Size) => twice(size.width) + LABEL;`,
                output: `const twice = (n: number) => n * 2;\ntype Size = { readonly width: number };\nexport const a = (size: Size) => twice(size.width) + 'x';`,
                errors: [
                    ['singleUse', 1],
                    ['singleUse', 2],
                    ['singleUse', 3],
                ],
            },
            {
                code: `type Box<A> = { readonly value: A };\nexport const a = (b: Box<number>) => b;`,
                errors: [['singleUse', 1]],
            },
            { code: `interface Descendant { readonly age: number }\nexport interface Root { readonly item: Descendant }`, errors: [['singleUse', 1]] },
            { code: `interface Cell<A> { readonly value: A }\nexport const read = (cell: Cell<number>) => cell.value;`, errors: [['singleUse', 1]] },
            { code: `export const use = () => {\ninterface Row { readonly key: string }\nreturn (row: Row) => row.key;\n};`, errors: [['singleUse', 2]] },
            { code: `const list = <A>(a: A) => [a]; export const b = list(1);`, errors: [['singleUse', 1]] },
            { code: `import { Schema } from 'effect'; const KEYS = ['a', 'b'] as const; export const S = Schema.Literals(KEYS);`, errors: [['singleUse', 1]] },
            { code: `const hint = 'use strict';\nhint;\nconnect();`, errors: [['singleUse', 1, null]] },
            { code: `connect()\nconst label = 'x';\n[1].map(() => label);`, errors: [['singleUse', 2, null]] },
            { code: 'const label = `x`;\nconnect()\nlabel.trim();', errors: [['singleUse', 1, null]] },
            {
                code: `const __proto__ = null;\nconsume({ __proto__ });`,
                output: `consume({ ['__proto__']: null });`,
                errors: [['singleUse', 1]],
            },
            {
                code: `import { Schema } from 'effect';\nconst KEYS = ['a', 'b'] as const;\nconst FIELDS = { a: Schema.String };\nconst TAGS = new Set(['x', 'y']);\nconst Mode = Schema.Literals(['on', 'off']);\nexport const Config = { keys: Schema.Literals(KEYS), schema: Schema.Struct(FIELDS), size: TAGS.size, isMode: Schema.is(Mode) };`,
                errors: [
                    ['singleUse', 2],
                    ['singleUse', 3],
                    ['singleUse', 4],
                    ['singleUse', 5],
                ],
            },
            {
                code: `interface CommentThis { /* this */ readonly a: string }\ninterface LiteralThis { readonly word: 'this' }\nexport const a = (x: CommentThis, y: LiteralThis) => [x, y];`,
                errors: [
                    ['singleUse', 1],
                    ['singleUse', 2],
                ],
            },
        ],
    },
    'no-dedupe-by-index-of': {
        valid: [
            `list.filter((each) => other.indexOf(each) === -1);`,
            `list.filter((each, index) => index === 0);`,
            `const list = [1, 2]; list.filter((each, index) => other.indexOf(each) === index);`,
            `const list = [1, 2]; list.filter((each, index) => list.indexOf(wanted) === index);`,
            `const list = [a, b]; list.filter((row, index) => list.findIndex((other) => other.ready) === index);`,
            `const list = [a, b]; list.filter((row, index) => list.findIndex((other) => other.id === row.parent) === index);`,
            `const list = [a, b]; list.filter((row, index, source) => source.findIndex((other) => other.id === row.id) !== index);`,
            `const list = { filter, indexOf }; list.filter((row, index) => list.indexOf(row) === index);`,
        ],
        invalid: [
            { code: `const list = [1, 2]; list.filter((each, index) => list.indexOf(each) === index);`, errors: [['scan', 1, [{ messageId: 'scan', output: `const list = [1, 2]; [...new Set(list)];` }]]] },
            { code: `[x, y].filter((each, index, list) => index === list.lastIndexOf(each));`, errors: [['scan', 1]] },
            {
                code: `const read = (rows: Row[]) => rows.filter((row, index) => rows.findIndex((candidate) => candidate.id === row.id) === index);`,
                errors: [['scan', 1]],
            },
        ],
    },
    'no-growing-array-in-reduce': {
        valid: [
            `import { Array } from 'effect'; Array.reduce(rows, '', (s, x) => s.concat(x));`,
            `const text = ['x', 'y'].reduce((s, item) => s.concat(item), '');`,
            `const last = [1, 2].reduce((acc, item) => acc.concat(item).slice(-2), []);`,
            `import { Array } from 'effect'; Array.reduce(rows, { current: [], previous: [] }, (state, row) => ({ current: [row], previous: [...state.current, row] }));`,
            `import { Array } from 'effect'; Array.reduce(rows, { recent: [] }, ({ recent }, row) => ({ recent: [...recent, row].slice(-4) }));`,
            `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, ({ kept }, row) => ({ kept: [...kept, row], ...override }));`,
            `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, ({ kept }, row) => ({ kept: [...kept] }));`,
            `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, ({ kept }, row) => { kept.length = 0; return { kept: [...kept, row] }; });`,
            `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, (state, row) => ({ kept: ask((state) => [...state.kept, row]) }));`,
            `const Array = { reduce }; Array.reduce(rows, { kept: [] }, ({ kept }, row) => ({ kept: [...kept, row] }));`,
            `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, (state, row) => { state.kept.length = 0; return { kept: [...state.kept, row] }; });`,
            `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, ({ kept }, row) => { save({ kept }); return { kept: [...kept, row] }; });`,
            `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, (state, row) => ({ kept: [...state.kept, row], previous: state.kept }));`,
            `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, (state, row) => ({ kept: [...state?.kept, row] }));`,
            `import { Array, Number, Struct } from 'effect'; Struct.makeReducer({ count: Number.ReducerSum }).combineAll(rows); Array.makeReducerConcat().combine(batch, other);`,
            `import { Array, Chunk, Struct } from 'effect'; Struct.makeReducer({ rows: Chunk.makeReducerConcat() }).combineAll(input); Array.makeReducerConcat().combineAll([one]);`,
            `import { Array, Struct } from 'effect'; Struct.makeReducer({ rows: Array.makeReducerConcat(), ...override }).combineAll(input);`,
            `const rows = [1, 2]; rows.reduce((acc, row) => row > 0 ? [...acc, row] : [], []);`,
            `const rows = Array.from(events); rows.reduce((acc, row) => row.reset ? [] : row.keep ? [...acc, row] : acc, []);`,
        ],
        invalid: [
            { code: `import { Array } from 'effect'; Array.reduce(rows, [], (xs, row) => xs.concat(row));`, errors: [['growing', 1]] },
            { code: `import { Array } from 'effect'; rows.pipe(Array.reduce([], (xs, row) => keep(row) ? xs.concat(row) : xs));`, errors: [['growing', 1]] },
            { code: `const rows = [1, 2]; rows.reduceRight((xs, x) => xs.concat(x), []);`, errors: [['growing', 1]] },
            { code: `const rows = Array.from(values);\nrows.reduce((acc, row) => [...acc, row], []);`, errors: [['growing', 2]] },
            { code: `import { Array } from 'effect';\nArray.reduce(rows, [], (acc, row) => keep(row) ? [...acc, row] : acc);`, errors: [['growing', 2]] },
            {
                code: `import { Array, Effect, Option } from 'effect';\nArray.reduce(rows, { kept: [] }, (state, row) => ({ ...state, kept: [...state.kept, row] }));\nArray.reduce({ kept: [] }, ({ kept: earlier }, row) => ({ kept: [row, ...earlier] }))(rows);\nEffect.reduce(rows, () => ({ kept: [] }), ({ kept }, row) => Option.match(read(row), { onNone: () => Effect.succeed({ kept }), onSome: (value) => Effect.map(expand(value), (one) => { return { kept: [...kept, one] }; }) }));`,
                errors: [
                    ['growing', 2],
                    ['growing', 3],
                    ['growing', 4],
                ],
            },
            {
                code: `import { Array, Effect, Option, pipe } from 'effect';\nArray.reduce(rows, { kept: [] }, (state, row) => ({ kept: [...state.kept, ...row.values] }));\npipe(rows, Array.reduce({ kept: [] }, ({ kept }, row) => ({ kept: [row, ...kept] })));\nEffect.reduce(rows, () => ({ kept: [] }), ({ kept }, row) => Option.match(read(row), { onNone: () => Effect.succeed({ kept }), onSome: (value) => expand(value).pipe(Effect.map((one) => ({ kept: [...kept, one] }))) }));\nEffect.reduce(rows, () => [], (kept, row) => Effect.succeed([...kept, row]));`,
                errors: [
                    ['growing', 2],
                    ['growing', 3],
                    ['growing', 4],
                    ['growing', 5],
                ],
            },
            {
                code: `import { Array, Number, Struct } from 'effect';\nconst row = Struct.makeReducer({ matches: Array.makeReducerConcat(), count: Number.ReducerSum });\nrow.combineAll(rows);\nStruct.makeReducer({ payload: Struct.makeReducer({ matches: Array.getReadonlyReducerConcat() }) }).combineAll(rows);\nArray.makeReducerConcat().combineAll(batches);`,
                errors: [
                    ['concat', 3],
                    ['concat', 4],
                    ['concat', 5],
                ],
            },
        ],
    },
    'no-two-pass-array': {
        valid: [
            `const rows = [2, 3]; rows.filter((x, i, all) => x !== all[i - 1]).map(f); rows.map(f, owner).filter(keep);`,

            `const rows = [1, 2]; rows.filter(active).map((value, i, kept) => value / kept.length);`,
            `const ids = users.values().filter(active).map(id).toArray();`,
            `const query = (stream: Stream) => stream.map(read).filter(ok);`,
            `import { Array } from 'effect'; const a = Array.take(Array.sort(list, order), 2); const b = list.toSorted()[index];`,
            `import { Array, pipe } from 'effect'; const a = Array.getSomes(xs); const b = pipe(xs, Array.filter(keep), Array.getSomes); const c = Array.filterMap(xs, read);`,
            `import { Array } from 'effect'; Array.getSomes(Iterator.from(rows).map(read));`,
            `const list = [3, 1]; const first = list.sort()[0]; save(list, first);`,
            `const cache = { toSorted: render }; cache.toSorted()[0];`,
            `import { Array } from 'effect'; helper.at(Array.sort(list, order), 0); [3, 1].toSorted()['head'];`,
            `new Map([...rows].map((row, index, list) => [index, list.length - row]));`,
            `function setup(Map) { return new Map([...keys].map((key) => [key, key])); }`,
            `import { Record } from 'effect'; const a = Record.getSomes(record);`,
            `new Map([...entries()].map((row) => [row.key, read(row)]));`,
            `new Map([...entries()].map((row) => [row, row]), release());`,
            `const roots = new Set([1, 2]); new Map([...roots].map((item) => [remove(roots, item), item]));`,
            `const roots = new Set([1, 2]); new Set([...roots].map((item) => item + read()));`,
            `const bounds = [1, 2] as const; Math.max(...bounds); Math.min(...[1, 2].map(Number));`,
            `function read(Math) { return Math.max(...unknown); } Number.max(0, 1);`,
            `import { Array, pipe } from 'effect'; pipe(xs, Array.sort(order), Array.take(2));`,
            `const values = [3, 1]; values.toSorted()['00'];`,
        ],
        invalid: [
            { code: `const project = (xs: readonly string[]) => xs.filter(keep).map(parse);`, errors: [['eager', 1, [{ messageId: 'eager', output: `const project = (xs: readonly string[]) => xs.values().filter(keep).map(parse).toArray();` }]]] },
            { code: `const xs = [1, 2]; xs['map'](double).filter(positive);`, errors: [['eager', 1, [{ messageId: 'eager', output: `const xs = [1, 2]; xs.values()['map'](double).filter(positive).toArray();` }]]] },
            { code: `import { Array } from 'effect';\nArray.head(Array.sort(order)(values));`, errors: [['sorted', 2]] },
            { code: `const values = [3, 1];\nvalues.toSorted()['0'];`, errors: [['sorted', 2]] },
            {
                code: `import { Array, pipe } from 'effect';\nArray.head(Array.sort(list, order));\npipe(list, Array.sortBy(order), Array.last);\n[a, b].toSorted(order)[0];\n[a, b].toSorted(order).at(-1);`,
                errors: [
                    ['sorted', 2],
                    ['sorted', 3],
                    ['sorted', 4],
                    ['sorted', 5],
                ],
            },
            {
                code: `import { Array, flow, pipe } from 'effect';\nArray.getSomes([a, b].map(read));\nArray.getSomes(Array.map(xs, read));\npipe(xs, Array.map(read), Array.getSomes);\nxs.pipe(Array.map(read), Array.getSomes);\nflow(Array.map(read), Array.getSomes);`,
                errors: [
                    ['twoPass', 2],
                    ['twoPass', 3],
                    ['twoPass', 4],
                    ['twoPass', 5],
                    ['twoPass', 6],
                ],
            },
            {
                code: `import { Array } from 'effect';\nconst roots = new Set(['a', 'b']);\nnew Map([...roots].map((root) => [root, root] as const));\nnew Set([...roots].map((root, index) => root + index));`,
                output: `import { Array } from 'effect';\nconst roots = new Set(['a', 'b']);\nnew Map(Iterator.from(roots).map((root) => [root, root] as const));\nnew Set(Iterator.from(roots).map((root, index) => root + index));`,
                errors: [
                    ['iterator', 3],
                    ['iterator', 4],
                ],
            },
            {
                code: `import { Array, pipe } from 'effect';\nArray.getSuccesses(Array.map(xs, read));\n(Array.sort(list, order) as readonly Item[])[0];\npipe(list, Array.sort(order)).at(-1);\nMath.max(...numbers);\nglobalThis.Math.min(0, ...numbers);\nMath.max(...[0, ...numbers]);`,
                output: `import { Array, pipe } from 'effect';\nArray.filterMap(xs, read);\n(Array.sort(list, order) as readonly Item[])[0];\npipe(list, Array.sort(order)).at(-1);\nMath.max(...numbers);\nglobalThis.Math.min(0, ...numbers);\nMath.max(...[0, ...numbers]);`,
                errors: [
                    ['resultPass', 2],
                    ['sorted', 3],
                    ['sorted', 4],
                    ['extreme', 5],
                    ['extreme', 6],
                    ['extreme', 7],
                ],
            },
        ],
    },
    'no-joined-key': {
        valid: [
            `const id = \`\\0virtual:\${name}\`; const row = \`\${a}/\${b}\`; text.split('\\0');`,
            `write([field, data].join('\\0')); write(\`\${field}\\0\${data}\`);`,
            `client.getOrInsert(\`\${page}/\${path}\`, value); const map = new Model.Map(); map.get(\`\${a}:\${b}\`);`,
            `const prefixes = new Set(); prefixes.has(\`prefix-\${name}\`);`,
            `const units = new Set(['kib', 'mbps']); units.has(\`\${first}\${second}\`);`,
            `const keys = new Set(); keys.has(total + offset + ':'); keys.has('prefix:' + name);`,
            `const table = new Map(); table.get(JSON.stringify([kind, member]));`,
            `function f(Map) { const table = new Map(); return table.get(\`\${a}:\${b}\`); }`,
            `import { HashMap } from 'effect'; HashMap.set(map, key, \`\${a}:\${b}\`);`,
        ],
        invalid: [
            {
                code: `const table = new Map(); table.get(\`\${a}\\0\${b}\`);\ntable.set([a, b].join(':'), value);`,
                errors: [
                    ['joined', 1],
                    ['joined', 2],
                ],
            },
            {
                code: `const table = new Map();\ntable.get(scope + ':' + name);\nconst held = 'base:' + scope + name; table.has(held);`,
                errors: [
                    ['joined', 2],
                    ['joined', 3],
                ],
            },
            {
                code: `import { HashMap, pipe } from 'effect';\nconst key = \`\${name}:\${part}\`;\nHashMap.has(map, key); HashMap.get(map, key);\npipe(map, HashMap.get([name, part].join()));\nHashMap.get(key)(map);\nnew Set([\`\${name}\${part}\`]);\nnew Map([[\`\${name}/\${part}\`, value]]);`,
                errors: [
                    ['joined', 2],
                    ['joined', 4],
                    ['joined', 6],
                    ['joined', 7],
                ],
            },
        ],
    },
    'no-range-by-last-index': {
        valid: [
            `import { Array } from 'effect'; Array.range(1, n); Array.range(0, n);`,
            `import { Array } from 'effect'; const n = 5; Array.range(0, n - 1); Array.range(2, 7 - 1);`,
            `import { Array } from 'effect'; const xs = [a, b] as const; Array.range(0, xs.length - 1);`,
            `import { Array } from 'effect'; const walk = (rows: readonly [string, ...string[]]) => Array.range(0, rows.length - 1);`,
            `import { Array } from 'effect'; const walk = (rows: readonly string[]) => rows.length > 0 ? Array.range(0, rows.length - 1) : [];`,
            `const Array = { range }; Array.range(0, n - 1);`,
        ],
        invalid: [
            { code: `import { Array } from 'effect'; Array.range(0, n - 1);`, errors: [['range', 1]] },
            { code: `import { range } from 'effect/Array'; range(2, finish - 1);`, errors: [['range', 1]] },
            { code: `import { Array } from 'effect';\nconst walk = (rows: readonly [first?: string]) => Array.range(0, rows.length - 1);`, errors: [['range', 2, [{ messageId: 'range', output: `const walk = (rows: readonly [first?: string]) => [...rows.keys()];` }]]] },
        ],
    },
    'no-guarded-unwrap': {
        valid: [
            `import { Option } from 'effect'; const read = (x) => Option.isSome(x) ? list.map((x) => x.value) : [];`,
            `import { Option } from 'effect'; const read = () => Option.isSome(next()) ? next().value : null;`,
            `import { Option } from 'effect'; const read = (x) => Option.isSome(x) ? true : x.value;`,
            `import { Result } from 'other'; const read = (x) => Result.isSuccess(x) ? x.success : null;`,
            `import { Option } from 'effect'; function* read(x) { return Option.isSome(x) ? yield* inspect(x.value) : 0; }`,
            `import { Option } from 'effect'; const read = (x) => Option.isSome(x) ? inspect(x, x.value) : x;`,
            `import { Option } from 'effect'; let value = Option.some(1); const read = Option.isSome(value) ? () => value.value : () => 0; value = Option.some(2);`,
        ],
        invalid: [
            { code: `import { Option } from 'effect';\nconst read = (x) => Option.isNone(x) ? fallback : x.value.name;`, output: `import { Option } from 'effect';\nconst read = (x) => Option.match(x, { onNone: () => fallback, onSome: (value) => value.name });`, errors: [['unwrapped', 2]] },
            { code: `import { Result } from 'effect';\nconst read = (x) => !Result.isFailure(x) ? fallback : x.failure;`, output: `import { Result } from 'effect';\nconst read = (x) => Result.match(x, { onFailure: (failure) => failure, onSuccess: () => fallback });`, errors: [['unwrapped', 2]] },
            { code: `import { isSuccess } from 'effect/Exit';\nconst read = (x) => isSuccess(x) ? f(x.value) : fallback;`, output: `import * as Exit from 'effect/Exit';\nconst read = (x) => Exit.match(x, { onFailure: () => fallback, onSuccess: (value) => f(value) });`, errors: [['unwrapped', 2]] },
            { code: `import { Option } from 'effect';\nconst read = (x) => Option.isSome(x) ? x.value : undefined;`, output: `import { Option } from 'effect';\nconst read = (x) => Option.getOrUndefined(x);`, errors: [['direct', 2]] },
            { code: `import { Result } from 'effect';\nconst read = (x) => !Result.isSuccess(x) ? null : x.success;`, output: `import { Result } from 'effect';\nconst read = (x) => Result.getOrNull(x);`, errors: [['direct', 2]] },
            { code: `import { Result } from 'effect';\nconst read = (x) => Result.isFailure(x) ? null : x.success;`, output: `import { Result } from 'effect';\nconst read = (x) => Result.getOrNull(x);`, errors: [['direct', 2]] },
            { code: `import { Exit } from 'effect';\nconst read = (x) => Exit.isFailure(x) ? undefined : x.value;`, output: `import { Exit } from 'effect';\nconst read = (x) => Exit.match(x, { onFailure: () => undefined, onSuccess: (value) => value });`, errors: [['unwrapped', 2]] },
        ],
    },
    'no-immediately-invoked-function': {
        valid: [
            `const a = (function* () { yield 1; })();`,
            `run(() => 1);`,
            `const response = (async () => await fetch(url))();`,
            `const result = (() => { using file = open(); return read(file); })();`,
            `const selected = (() => { if (done) return saved; return load(); })();`,
            `const apply = (function () { return this.value; }).call(record);`,
            `const args = (function () { return Array.from(arguments); })(1, 2);`,
            `const result = ready && (() => { const file = open(); return read(file); })();`,
            `const schema = { get name() { return run((() => { const text = read(); return clean(text); })()); } };`,
        ],
        invalid: [{ code: `const a = (() => 1)();`, output: `const a = 1;`, errors: [['invoked', 1]] }],
    },
    'no-empty-object-spread': {
        valid: [`const out = { ...(ready && { value }) };`, `const out = { ...(ready ? { value } : { failed }) };`, `call(...(ready ? args : {}));`],
        invalid: [
            { code: `const out = { ...(ready ? { value } : {}) };`, errors: [['empty', 1]] },
            { code: `const out = { ...(x === undefined ? {} : { x }) };`, output: `const out = { ...(x !== undefined && { x }) };`, errors: [['empty', 1]] },
        ],
    },
    'no-imperative': {
        valid: [
            `function sample(run, count) { for (let i = 1; i < count; i += 1) { run(); } return run(); }`,
            `async function measure(work, n) { for (let j = 0; j < n; j++) { await work(); } }`,
            `import { defineRule } from '@oxlint/plugins'; export const rule = defineRule({ create: (context) => ({ IfStatement: (node) => { if (node.alternate !== null) { context.report({ node }); } } }) });`,
            `export class Scope extends Base { [Symbol.dispose]() { if (this.open) { this.close(); } } }`,
            `element.addEventListener('keydown', ({ key }) => { if (key === 'Escape') { hide(); } });`,
            `import { Deferred, Effect } from 'effect'; register({ onAdd: () => { if (ready()) { Deferred.doneUnsafe(opened, Effect.void); } } });`,
            `import { offerUnsafe } from 'effect/Queue'; element.addEventListener('message', (event) => { if (wanted(event)) { offerUnsafe(queue, event); } });`,
            `const onKeyUp = (event: KeyboardEvent): void => { if (event.key === 'Alt') { event.preventDefault(); } }; addEventListener('keyup', onKeyUp); removeEventListener('keyup', onKeyUp);`,
            `import { NodeRuntime } from '@effect/platform-node'; export const a = 1; if (import.meta.main) { NodeRuntime.runMain(a); }`,
            `import { Effect } from 'effect'; import { NodeRuntime } from '@effect/platform-node/NodeRuntime'; export const io = 1; if (import.meta.main) { NodeRuntime.runMain(Effect.gen(function* () { return yield* Effect.succeed(io); })); }`,
            `export const Api = {\nwrite: (key: string): void => {\nif (key !== '') { store(key); }\n},\n};`,
            `input.onEvery((item) => { if (item.ok) { report(item); } });`,
            `host.forEach((item) => { if (item.ok) { report(item); } });`,
        ],
        invalid: [
            {
                code: `let a = 1;\nfor (const b of c) d(b);\nwhile (e) f();\nif (a) { b(); } else if (c) { d(); }`,
                errors: [
                    ['binding', 1],
                    ['loop', 2],
                    ['loop', 3],
                    ['host', 4],
                ],
            },
            {
                code: `export const f = (x: number) => {\nif (x > 1) { return 1; }\nreturn 2;\n};\nelement.addEventListener('click', () => {\nif (busy) { return; }\nrun();\n});`,
                output: `export const f = (x: number) => {\nreturn x > 1 ? 1 : 2;\n};\nelement.addEventListener('click', () => {\nif (busy) { return; }\nrun();\n});`,
                errors: [
                    ['value', 2],
                    ['host', 6],
                ],
            },
            {
                code: `import { Effect } from 'effect';\nexport const f = Effect.fnUntraced(function* (dryRun: boolean) {\nif (dryRun) { return yield* Effect.log('dry'); }\nif (changed) { yield* write; }\n});\nexport const g = Effect.sync(() => {\nif (ready) { start(); }\n});`,
                output: `import { Effect } from 'effect';\nexport const f = Effect.fnUntraced(function* (dryRun: boolean) {\nif (dryRun) { return yield* Effect.log('dry'); }\nyield* changed ? write : Effect.void;\n});\nexport const g = Effect.sync(() => {\nif (ready) { start(); }\n});`,
                errors: [
                    ['effect', 3],
                    ['effect', 4],
                ],
            },
            { code: `import { Effect } from 'effect';\nif (import.meta.main) { run(Effect.succeed(1)); } else { load(); }`, errors: [['effect', 2]] },
            {
                code: `import { Deferred } from 'effect';\nexport const choose = () => { if (Deferred.isDoneUnsafe(ready)) { return 'ready'; } return 'waiting'; };`,
                output: `import { Deferred } from 'effect';\nexport const choose = () => { return Deferred.isDoneUnsafe(ready) ? 'ready' : 'waiting'; };`,
                errors: [['value', 2]],
            },
            { code: `import { Deferred } from 'effect';\nregister({ onAdd: () => { if (ready()) { run(Deferred.succeed(opened, true)); } } });`, errors: [['effect', 2]] },
            { code: `const visit = (items: readonly Item[]) => items.forEach((item) => {\nif (item.ok) { report(item); }\n});`, errors: [['traversal', 2]] },
            { code: `import { Array } from 'effect';\nArray.forEach(items, (item) => {\nif (item.ok) { report(item); }\n});`, errors: [['traversal', 3]] },
            { code: `const choose = (kind: 'file' | 'directory') => {\nswitch (kind) { case 'file': return 'open'; default: return 'walk'; }\n};`, errors: [['value', 2]] },
            { code: `function visit(run, values) { for (let i = 0; i < values.length; i++) { run(values[i]); } }`, errors: [['loop', 1]] },
            { code: `async function gather(read, n) { for (let i = 0; i < n; i++) { results.push(await read()); } }`, errors: [['loop', 1]] },
            { code: `function drain(run, n) { for (let i = 0; i < n; i++) { run(); clear(); } }`, errors: [['loop', 1]] },
            { code: `function poll(n) { for (let i = 0; i < n; i++) { fetch(); } }`, errors: [['loop', 1]] },
        ],
    },
    'no-local-array-mutation': {
        valid: [
            `const register = (deps: string[]) => { deps.push('a'); }; config.configFileDependencies.push('b');`,
            `const seq = makeHostSeq(); seq.push(1); const stack = new Stack(); stack.pop();`,
            `import { Array } from 'effect'; const xs = [3, 1, 2]; const a = Array.sort(xs, order); const b = xs.toSorted(); const c = xs.toReversed();`,
            `import { Option } from 'effect'; const mapped = Option.map(input, (x) => x); mapped.push();`,
            `const open = (Array, source) => { const a = Array.from(input); const b = source.map(f); a.push(1); b.push(1); };`,
            `const nativeSlice = text.slice(0); nativeSlice.fill(0);`,
            `const cycle = (cycle).map(f); cycle.push(1);`,
            `import { Array } from 'effect'; const xs = Array.fromIterable(external); xs.reverse();`,
            `const data = [1, 2]; data[metadata] = marker;`,
            `const data = [1, 2]; ({ [data[0]]: entry.value } = values);`,
            `const rows = [1].reduce((out, n) => { out = external; out.push(n); return out; }, []);`,
        ],
        invalid: [
            {
                code: `const xs: number[] = [];\nxs.push(1);\nxs.pop();\nxs.shift();\nxs.unshift(0);\nxs.splice(0, 1);\nxs.sort();\nxs.reverse();\nxs.fill(0);\nxs.copyWithin(0, 1);\nconst ys = new Array<number>();\nys.push(2);\nconst fromArr = Array.from(src);\nfromArr.push(1);\nconst spreadArr = [...src];\nspreadArr.sort();\nconst slicedArr = spreadArr.slice();\nslicedArr.reverse();\nconst mappedArr = globalThis.Array.from(src).map((x) => x);\nmappedArr.push(1);`,
                errors: [
                    ['mutation', 2],
                    ['mutation', 3],
                    ['mutation', 4],
                    ['mutation', 5],
                    ['mutation', 6],
                    ['mutation', 7],
                    ['mutation', 8],
                    ['mutation', 9],
                    ['mutation', 10],
                    ['mutation', 12],
                    ['mutation', 14],
                    ['mutation', 16],
                    ['mutation', 18],
                    ['mutation', 20],
                ],
            },
            { code: `import { Array } from 'effect';\nconst copy = Array.copy(source);\ncopy.reverse();`, errors: [['mutation', 3]] },
            { code: `export const use = (items: readonly number[]) => { const copy = items.map(f); copy.reverse(); };`, errors: [['mutation', 1]] },
            {
                code: `const rows = [0];\nconst index = 0; rows[index]++;\nrows.length = 0;`,
                errors: [
                    ['indexed', 2],
                    ['indexed', 3],
                ],
            },
            { code: `const rows = [1].reduce((out, n) => {\nout.push(n);\nreturn out;\n}, []);`, errors: [['mutation', 2]] },
            { code: `const rows = Array.from(values);\nconst append = 'push'; rows[append](5);`, errors: [['mutation', 2]] },
            { code: `const rows = [1, 2];\n[rows[0], { content: rows[1] }] = [9, { content: 8 }];`, errors: [['indexed', 2]] },
        ],
    },
    'no-lifted-condition': {
        valid: [
            `import { Effect, Option } from 'effect'; export const a = Effect.when(run, isReady); export const b = Option.liftPredicate(value, (each) => each > 1);`,
            `import { Result } from 'effect'; export const a = Result.flatMap(Result.liftPredicate(isReady, () => fallback));`,
            `import { Option } from 'effect'; Option.filter(value, () => count++ > 0);`,
            `import { Option } from 'effect'; Option.liftPredicate(value, ({ id }) => allowed);`,
            `import { Match } from 'effect'; Match.when(() => ready, derive);`,
            `const choose = (config) => config.filter(() => enabled);`,
            `import { Effect } from 'effect'; Effect.succeed(value).pipe(Effect.filterOrFail(isValid, () => invalid));`,
            `import { Effect } from 'effect'; function* run() { yield* Effect.when(open(), Effect.succeed(count++ > 1)); }`,
            `import { Effect } from 'effect'; const result = Effect.when(use, Effect.succeed(ready));`,
            `import { Option } from 'effect'; const defer = Option.filter(() => ready); const ready = true; defer(x);`,
            `import { Option } from 'effect'; function read() { return Option.filter(Option.none(), () => later); const later = true; }`,
            `import { Array } from 'effect'; Array.filter(getCursor(), () => false);`,
        ],
        invalid: [
            {
                code: `import { Effect } from 'effect';\nfunction* f() {\n    yield* Effect.when(fail, Effect.succeed(a > 1));\n    yield* fail.pipe(Effect.when(Effect.succeed(b)));\n}`,
                output: `import { Effect } from 'effect';\nfunction* f() {\n    yield* a > 1 ? fail : Effect.void;\n    yield* b ? fail : Effect.void;\n}`,
                errors: [
                    ['when', 3],
                    ['when', 4],
                ],
            },
            { code: `import { Option } from 'effect';\nconst choose = (value, ready) => Option.liftPredicate(value, () => ready);`, output: `import { Option } from 'effect';\nconst choose = (value, ready) => ready ? Option.some(value) : Option.none();`, errors: [['ignored', 2]] },
            { code: `import { Option } from 'effect';\nexport const select = (option, ready) => option.pipe(Option.filter(() => ready));`, output: `import { Option } from 'effect';\nexport const select = (option, ready) => ready ? option : Option.none();`, errors: [['ignored', 2]] },
            { code: `import { constFalse, Option } from 'effect';\nOption.filter(value, constFalse);`, errors: [['ignored', 2]] },
        ],
    },
    'no-discarded-branch': {
        valid: [
            `import { Array, Function, Option } from 'effect'; run(test ? act : Function.constVoid); const a = Option.map(x, act); Option.match(x, { onNone: () => skip(), onSome: act }); const run = () => Option.match(x, { onNone: () => undefined, onSome: read }); Array.match(xs, { onEmpty: () => 0, onNonEmpty: sum });`,
            `import { Function, Option } from 'effect'; const result = Option.match(x, { onNone: Function.constVoid, onSome: length }); consume(result);`,
            `import { Function } from 'effect'; const value = (empty ? Function.constVoid : read)(); consume(value);`,
            `import { Array, Function } from 'effect'; Array.match(items, { onEmpty: Function.constVoid, ...handlers });`,
            `import { Array, Function } from 'effect'; const choices = { onNone: Function.constVoid, onEmpty: initialize, onNonEmpty: read }; Array.match(items, choices);`,
            `import { Function, Option, UndefinedOr } from 'effect'; Option.tap(value, act); Option.map(value, act); UndefinedOr.match(value, { onUndefined: Function.constVoid, onDefined: act }); (test ? Function.constVoid : act)();`,
            `import { Array, Effect } from 'effect'; const tasks = Array.map(inputs, (id) => Effect.sync(() => write(id))); Effect.all(tasks);`,
            `import { Effect, Option } from 'effect'; function* run() { yield* Option.match(x, { onNone: () => Effect.void, onSome: Effect.succeed }); }`,
            `import { Effect, Option } from 'effect'; Option.tap(x, (n) => Effect.sync(() => write(n)).pipe(Effect.runSync));`,
            `import { Effect } from 'effect'; [1, 2].forEach(async (id) => { await write(id); });`,
            `import { Effect } from 'effect'; [1, 2].forEach((id) => { Effect.runSync(Effect.sync(() => write(id))); });`,
            `import { Effect } from 'effect'; [1, 2].forEach((id) => { const prepare = () => Effect.sync(() => write(id)); record(prepare); });`,
        ],
        invalid: [
            {
                code: `import { Array, Effect, Function, Option, Result } from 'effect';\nOption.map(x, Function.identity);\nx.pipe(Option.filter(test), Option.tap(Effect.log));\nOption.match(x, { onNone: () => undefined, onSome: () => Effect.sync(act) });\nconst held = Result.tap(x, Effect.succeed);\nArray.match(xs, { onEmpty: () => false, onNonEmpty: Function.identity });\n[1, 2].forEach((n) => Effect.sync(() => act(n)));`,
                errors: [
                    ['value', 2],
                    ['effect', 3],
                    ['effect', 4],
                    ['effect', 5],
                    ['value', 6],
                    ['effect', 7],
                ],
            },
            { code: `import { Effect, Option } from 'effect';\nOption.tap(x, (n) => n > 0 ? Effect.sync(() => write(n)).pipe(Effect.asVoid) : Effect.void);`, errors: [['effect', 2]] },
            { code: `import { Effect, Array } from 'effect';\nArray.forEach(Effect.log)(rows);`, errors: [['effect', 2]] },
            { code: `import { Effect } from 'effect';\n[1, 2].forEach(() => Effect.never);`, errors: [['effect', 2]] },
            { code: `import { Effect } from 'effect';\n[1, 2].forEach((id) => Effect.map(store(id), project));`, errors: [['effect', 2]] },
            { code: `import { Effect } from 'effect';\nfunction write(id: number) { return Effect.sync(() => store(id)); }\n[1, 2].forEach(write);\nwatch(write);`, errors: [['effect', 3]] },
            { code: `import { Effect } from 'effect';\n[1, 2].forEach((id) => { audit(id); return Effect.sync(() => store(id)); });`, errors: [['effect', 2]] },
            { code: `import { Effect } from 'effect';\n[1, 2].forEach((id) => { if (id === 2) return Effect.sync(() => store(id)); });`, errors: [['effect', 2]] },
            { code: `import { Effect } from 'effect';\n[1, 2].forEach((id) => Effect.gen(function* () { yield* store(id); }));`, errors: [['effect', 2]] },
            { code: `import { Function, Option } from 'effect';\nvoid (audit(), Option.map(value, Function.identity) satisfies Option.Option<number>);`, errors: [['value', 2]] },
        ],
    },
    'no-negated-conjunction': {
        valid: ['if (!(a || b)) {}', 'if (!!(a && b)) {}', 'consume(!(a && !b))', 'const x = !(a && (b || !c))', 'function f(Boolean) { return Boolean(!(!a && b)) }', 'if (~(a && b)) {}'],
        invalid: [
            { code: 'if (!(a && b)) {}', errors: [['negated', 1]], output: 'if (!a || !b) {}' },
            { code: 'if (!(!a && (b !== c && !d))) {}', errors: [['negated', 1]], output: 'if (a || b === c || d) {}' },
            { code: 'const x = c && !(!a && b)', errors: [['negated', 1]], output: 'const x = c && (!!a || !b)' },
            { code: 'if (!(!a && !b) ?? c) {}', errors: [['negated', 1]], output: 'if ((!!a || !!b) ?? c) {}' },
            { code: 'const x = !(a >= NaN && (b ? c : d) && (e = f()))', errors: [['negated', 1]], output: 'const x = !(a >= NaN) || !(b ? c : d) || !(e = f())' },
            { code: 'function f() { return!(a===b&&c) }', errors: [['negated', 1]], output: 'function f() { return a!==b||!c }' },
            { code: String.raw`function f() { return!(\u0061===b&&c) }`, errors: [['negated', 1]], output: String.raw`function f() { return \u0061!==b||!c }` },
            { code: 'const x = !(a && (/* group */ b && c))', errors: [['negated', 1]], output: 'const x = !a || (/* group */ !b || !c)' },
            { code: 'const f = () => !({}.x === a && b // why\n)', errors: [['negated', 1]], output: 'const f = () => ({}.x !== a || !b // why\n)' },
            { code: 'const x = !(a /* === */ === "&&" && (/* keep */ b))', errors: [['negated', 1]], output: 'const x = a /* === */ !== "&&" || !(/* keep */ b)' },
            { code: 'call()\n!(a && b) && c', errors: [['negated', 2]] },
            { code: 'run()\n!(<number>x === 1 && b)', errors: [['negated', 2]] },
            { code: `!(${'a && ('.repeat(32)}b${')'.repeat(33)}`, errors: [['negated', 1]], output: `${'!a || '.repeat(32)}!b` },
            { code: 'const x = !(!!a && b)', errors: [['negated', 1]], output: 'const x = !a || !b' },
        ],
    },
    'no-negated-disjunction': {
        valid: ['if (!(a && b)) {}', 'if (!!(a || b)) {}', 'consume(!(a || !b))', 'if (!(a || b && c)) {}', 'if (!((a) && b || c || d)) {}', 'if (!(a ?? b)) {}'],
        invalid: [
            { code: 'if (!(a || b)) {}', errors: [['negated', 1]], output: 'if (!a && !b) {}' },
            { code: 'if (!(a && b || c)) {}', options: [{ enforceForMixedOperators: true }], errors: [['negated', 1]], output: 'if (!(a && b) && !c) {}' },
            { code: 'if (!((a && b) || (c ?? d) || false)) {}', errors: [['negated', 1]], output: 'if (!(a && b) && !(c ?? d) && true) {}' },
            { code: 'const x = !(a as string || b) satisfies boolean', errors: [['negated', 1]], output: 'const x = (!(a as string) && !b) satisfies boolean' },
            { code: 'if (!(!a || b) && c) {}', errors: [['negated', 1]], output: 'if (a && !b && c) {}' },
            { code: 'function f() { return !(// why\na || b // keep\n) }', errors: [['negated', 1]], output: 'function f() { return (// why\n!a && !b // keep\n) }' },
            { code: 'export default !(async /* keep */ function () {} == x || y)', errors: [['negated', 1]], output: 'export default (async /* keep */ function () {} != x && !y)' },
            { code: 'run()\n!([x][0] === 1 || b)', errors: [['negated', 2]] },
        ],
    },
    'prefer-undefined-or': {
        valid: [
            `import { Option } from 'effect'; Option.fromNullishOr(value ?? fallback); Option.fromUndefinedOr(value ?? null); function f(undefined) { return Option.fromNullishOr(x ?? undefined); }`,
            `import { Option } from 'effect'; export const a = Option.fromUndefinedOr(x).pipe(Option.filter(test), Option.match({ onNone, onSome }));`,
            `import { Option } from 'effect'; const a = Option.match(Option.fromNullishOr(value), { onNone, onSome });`,
            `import { Option } from 'effect'; const a = Option.fromNullishOr(value).pipe(Option.map(project), Option.getOrUndefined);`,
        ],
        invalid: [
            {
                code: `import { Option, pipe } from 'effect';\nOption.fromNullishOr(value ?? null);\npipe(input ?? undefined, Option.fromNullishOr);`,
                output: `import { Option } from 'effect';\nOption.fromNullishOr(value ?? null);\nOption.fromNullishOr(input);`,
                errors: [
                    ['coalesce', 2],
                    ['coalesce', 3],
                ],
            },
            { code: `import { Option } from 'effect';\nconst a = Option.match(Option.fromUndefinedOr(x), { onNone, onSome });`, output: `import { UndefinedOr } from 'effect';\nconst a = UndefinedOr.match(x, { onUndefined: onNone, onDefined: onSome });`, errors: [['wrapped', 2]] },
            { code: `import { Option } from 'effect';\nconst a = Option.getOrUndefined(Option.fromUndefinedOr(open()));`, output: `const a = open();`, errors: [['direct', 2]] },
            { code: `import { Option, pipe } from 'effect';\nconst a = pipe(value, Option.fromNullishOr, Option.getOrUndefined);`, output: `const a = value ?? undefined;`, errors: [['nullish', 2]] },
            { code: `import { Option } from 'effect';\nconst a = Option.getOrNull(Option.fromUndefinedOr(open()));`, output: `const a = open() ?? null;`, errors: [['nullish', 2]] },
            { code: `import { Option } from 'effect';\nconst a = Option.fromUndefinedOr(value).pipe(Option.map(project), Option.getOrUndefined);`, output: `import { UndefinedOr } from 'effect';\nconst a = UndefinedOr.map(value, project);`, errors: [['mapped', 2]] },
            { code: `import { Option } from 'effect';\nconst a = Option.getOrElse(Option.fromUndefinedOr(value), onNone);`, output: `const a = value === undefined ? onNone() : value;`, errors: [['fallback', 2]] },
            { code: `import { Option } from 'effect';\nconst a = Option.isSome(Option.fromNullishOr(value));`, output: `import { Predicate } from 'effect';\nconst a = Predicate.isNotNullish(value);`, errors: [['presence', 2]] },
        ],
    },
    'single-export': {
        valid: [
            `export type Entry = string; export const Entry = parse;`,
            `export interface Issue { readonly message: string } export type Report = { readonly issues: readonly Issue[] };`,
            `interface Reply { readonly line: string }; export type { Reply }; export const reply = () => ({ line: '' }) satisfies Reply;`,
            `type Cause = string; type Reply = { readonly cause: Cause }; const reply = (): Reply => ({ cause: '' }); export { type Cause, reply };`,
            `type Entry = string; const Entry = parse; export { type Entry }; export { Entry as default };`,
            `import { entry } from 'host'; export { entry }; export const run = start();`,
            `import { Context } from 'effect'; export class Cache extends Context.Service<Cache>()('Cache', { make: open }) {}`,
            `export function read(input: string): string; export function read(input: number): number; export function read(input: string | number) { return input; }`,
            `export interface Row { readonly id: string } export const read = (): Row => { const output: Row = { id: 'a' }; return output; };`,
        ],
        invalid: [
            { code: `export type UserId = string;\nexport interface LogReader { read(): string; }`, errors: [['second', 2]] },
            { code: `export type Unrelated = string;\nexport function read() { return 1; }`, errors: [['second', 1]] },
            { code: `export type InternalLabel = string;\nexport function read(): number { const label: InternalLabel = 'abc'; return label.length; }`, errors: [['second', 1]] },
            { code: `export type InternalLabel = string;\nexport const read = (): number => { const label: InternalLabel = 'abc'; return label.length; };`, errors: [['second', 1]] },
            { code: `type Item = string;\ntype Other = number;\nexport type { Item, Other };`, errors: [['second', 3]] },
            { code: `const a = 1;\nexport const b = 2;\nexport { a };`, errors: [['second', 3]] },
            { code: `import { Schema } from 'effect'; export class A extends Schema.Class<A>('A')({}) {}\nexport class B extends Schema.Opaque<B>()(Schema.Struct({})) {}`, errors: [['second', 2]] },
            {
                code: `import { Context, Layer } from 'effect'; export const Cache = Context.Service('Cache');\nexport const local = Layer.succeed(Cache, store);\nexport const shared = local;`,
                errors: [
                    ['second', 2],
                    ['second', 3],
                ],
            },
            { code: `export const entry = make();\nexport default entry;`, errors: [['second', 2]] },
            { code: `export const entry = make();\nexport function read(input: string): string;\nexport function read(input: number): number;\nexport function read(input: string | number) { return input; }`, errors: [['second', 2]] },
        ],
    },
    'no-reexport': {
        valid: [`import { a } from 'x'; const b = a(); export { b };`, `import { config } from 'testing'; export default config;`, `export { ClusterDurableQueue, ClusterEntity, ClusterSingleton, ClusterWorkflow } from '@effect/platform-cloudflare/CloudflareDurableObjects';\nexport { default } from './service';`],
        invalid: [
            { code: `import * as upstream from 'upstream';\nconst exported = upstream;\nexport default exported;`, errors: [['reexport', 3]] },
            { code: `import * as upstream from 'upstream';\nexport const { read } = upstream;`, errors: [['reexport', 2]] },
            { code: `import { read } from 'upstream';\nconst first = read;\nconst second = first;\nexport { second };`, errors: [['reexport', 4]] },
            { code: `import * as upstream from 'upstream';\nexport const read = upstream.read;`, errors: [['reexport', 2]] },
            {
                code: `export * from 'domain';\nexport * as protocol from 'wire';\nexport type * from 'types';`,
                errors: [
                    ['reexport', 1],
                    ['reexport', 2],
                    ['reexport', 3],
                ],
            },
            { code: `export { ClusterDurableQueue, ClusterEntity, ClusterSingleton, ClusterWorkflow } from '@effect/platform-cloudflare/CloudflareDurableObjects';`, errors: [['reexport', 1]] },
            { code: `export { default } from 'http';`, errors: [['reexport', 1]] },
            { code: `export { ClusterEntity as Alias } from '@effect/platform-cloudflare/CloudflareDurableObjects';`, errors: [['reexport', 1]] },
            { code: `export { setInitializer } from '@effect/platform-cloudflare/CloudflareDurableObjects';`, errors: [['reexport', 1]] },
            { code: `export { ClusterDurableQueue, ClusterEntity, ClusterSingleton, ClusterWorkflow } from '@effect/platform-cloudflare/CloudflareDurableObjects';\nexport { default } from './service';\nexport { unused } from './service';`, errors: [['reexport', 3]] },
            {
                code: `import { a } from 'x';\nexport { a };\nexport { b } from 'y';`,
                errors: [
                    ['reexport', 2],
                    ['reexport', 3],
                ],
            },
        ],
    },
    'no-forwarded-member': {
        valid: [
            `class Base { protected name = ''; } export class Sample extends Base { static parse() { return new Sample(); } static nameOf() { return Sample.parse().name; } }`,
            `export class Sample { static parse(input: string) { return read(input); } static nameOf(input: string) { return Sample.parse(input).name; } }`,
            `export class Sample { constructor(protected readonly name: string) {} static parse(input: string) { return new Sample(input); } static nameOf(input: string) { return Sample.parse(input).name; } }`,
            `export class Sample { static parse(input: string) { return { name: input }; } static nameOf(@Inject() input: string) { return Sample.parse(input).name; } }`,
            `export class Sample { private static parse(input: string) { return { name: input }; } static nameOf(input: string) { return Sample.parse(input).name; } }`,
            `export class Sample { static parse(input: string) { return { name: input }; } static nameOf(input: string) { return Sample.parse(input.trim()).name; } }`,
            `export class Sample { static parse(input: string) { return { name: input }; } static nameOf(Sample: Source) { return Sample.parse(Sample).name; } }`,
            `export class Sample { static parse(input: string) { return { name: input }; } static async nameOf(input: string) { return Sample.parse(input).name; } }`,
            `export class Sample { private readonly name = ''; static parse(input: string) { return new Sample(input); } static nameOf(input: string) { return Sample.parse(input).name; } }`,
            `export class Sample { static parse(input: string) { return { name: input }; } static nameOf(input: string): string; static nameOf(input: string) { return Sample.parse(input).name; } }`,
            `const read = (code: number) => code + 2; export class Decoder { readonly read = read; }`,
            `export const Reflector = { get self() { return Reflector; } };`,
            `export namespace State { export const read = () => 1; }`,
            `const receiver = { read: () => 1 }; export const entry = { read: receiver.read };`,
            `class Device { static read() { return 1; } } export type { Device }; export const driver = { read: Device.read };`,
            `import { FillRule } from 'clipper2-ts'; export const Polygon = { fillRule: { nonzero: FillRule.NonZero, evenodd: FillRule.EvenOdd } as const satisfies Record<FillMode, FillRule> };`,
            `import { Span } from 'text'; export const Kerning = { units: Span.graphemes, calibrate: (face) => calibrate(face) };`,
            `class Device { protected static inputChannels = 4; } export class Transform extends Device { static get channels() { return Device.inputChannels; } }`,
            `import { host } from 'sdk'; export const X = { read: host?.read };`,
            `const a = (n: number): number => (n > 0 ? a(n - 1) : 0); const X = { a, b: Owner.b } as const; export { X };`,
            `const a = 1; const X = { a, twice: a * 2 } as const; export { X };`,
            `const { A, B } = make(); const c: Set<number> = new Set(); const X = { A, B, c }; export { X };`,
            `export class Transform { readonly #device = open(); get inputChannels() { return this.#device.inputChannels; } }`,
            `export class Transform { readonly device = open(); get channels() { return this.device.inputChannels; } set channels(value: number) { this.device.configure(value); } }`,
            `export const Transform = { device: open(), set channels(value: number) { this.device.configure(value); }, get channels() { return this.device.inputChannels; } };`,
            `const initial = { device: open(1), get channels() { return this.device.inputChannels; } }; export const Transform = { ...initial, device: open(2) };`,
            `export class Transform { private readonly input = open(); protected readonly output = open(); get inputChannels() { return this.input.inputChannels; } get outputChannels() { return this.output.outputChannels; } }`,
            `export class Transform { constructor(private readonly device: Device) {} get inputChannels() { return this.device.inputChannels; } }`,
            `export class Device { protected static inputChannels = 4; } export class Transform extends Device { static get inputChannels() { return Device.inputChannels; } }`,
            `const owner = open(); export const facade = { inputChannels: owner.inputChannels };`,
            `const inputChannels = readChannels(); updateProfile(); export const transform = { inputChannels };`,
            `const inputChannels = readChannels(); export const transform = { profile: updateProfile(), inputChannels };`,
            `const inputChannels = readChannels(); export class Transform { get inputChannels() { return inputChannels; } }`,
            `declare function mode<T extends 'read' | 'write' = 'read'>(): T; const access = mode(); export const X = { access } satisfies { access: 'read' | 'write' };`,
            `const __proto__ = () => 0; export const X = { __proto__ };`,
            `import { read } from 'io'; const Object = { assign: (target, defaults, handler) => handler() }; export const X = Object.assign({}, { read }, build);`,
            `import { read } from 'io'; export const X = Object.assign({}, { read }, { read: () => read(defaults) });`,
            `import { read } from 'io'; export const X = Object.fromEntries([['read', read], ['read', () => read(defaults)]]);`,
            `import { read } from 'io'; export const X = Object.fromEntries([['read', read], ...overrides]);`,
            `import { read } from 'io'; export const X = Object.assign({ set read(operation) { register(operation); } }, { read });`,
            `import { read } from 'io'; export class X { private static options = { read }; }`,
            `import { read } from 'io'; export const X = { read, ...overrides };`,
            `import { read } from 'io'; export const X = { set read(path: string) { use(path); }, get read() { return wrap(read); } };`,
        ],
        invalid: [
            { code: `class Sample { static parse(input: string) { return { name: input }; }\nstatic nameOf(input: string) { return Sample.parse(input).name; } } export { Sample };`, errors: [['forwarded', 2]] },
            { code: `import { Data } from 'effect'; export class Sample extends Data.Class<{ readonly value: string }> { static parse(input: string): Sample { return cached(input); }\nstatic valueOf(input: string) { return Sample.parse(input).value; } }`, errors: [['forwarded', 2]] },
            { code: `export class Sample { static parse(input: string) { return new Sample(input); } at(n: number) { return this.nodes[n]; }\nstatic at(input: string, n: number) { return Sample.parse(input).at(n); } }`, errors: [['forwarded', 2]] },
            { code: `import { read } from 'host';\nconst key = 'extra';\nexport const Owner = { read, [key]: 1 };`, errors: [['imported', 3]] },
            { code: `import { read } from 'host';\nexport class Owner { readonly read = read; }`, errors: [['imported', 2]] },
            {
                code: `import * as io from 'io';\nexport const X = { wrapped: (io.read as typeof io.read), io };`,
                errors: [
                    ['forwarded', 2],
                    ['namespace', 2],
                ],
            },
            { code: `import { read } from 'io';\nexport const X = Object.fromEntries([['read', read]]);`, errors: [['imported', 2]] },
            {
                code: `import * as io from 'io';\nconst dispatch = { read: io.read };\nexport const X = { attachment: [dispatch, { write: io.write }] as const };`,
                errors: [
                    ['forwarded', 2],
                    ['forwarded', 3],
                ],
            },
            { code: `import * as io from 'io';\nexport const X = { attachment: { read: io.read } };`, errors: [['forwarded', 2]] },
            { code: `import * as io from 'io';\nexport const X = { ...io };`, errors: [['namespace', 2]] },
            { code: `import * as io from 'io';\nexport const X = Object.assign({}, io, { read: () => io.read(defaults) });`, errors: [['namespace', 2]] },
            { code: `import { read } from 'io';\nexport const X = Object.freeze({ ...{ read } });`, errors: [['imported', 2]] },
            { code: `import * as io from 'io';\nexport namespace X { export const read = io.read; }`, errors: [['forwarded', 2]] },
            {
                code: `import * as io from 'io';\nexport namespace X { export const read = io.read; export const write = io.write; }`,
                errors: [
                    ['forwarded', 2],
                    ['forwarded', 2],
                ],
            },
            {
                code: `import { b, Owner } from 'x';\nconst a = () => 1;\nconst X = {\n    a,\n    b,\n    c: Owner.c,\n} as const;\nexport { X };`,
                output: `import { b, Owner } from 'x';\nconst X = {\n    a: () => 1,\n    b,\n    c: Owner.c,\n} as const;\nexport { X };`,
                errors: [
                    ['local', 4],
                    ['imported', 5],
                    ['forwarded', 6],
                ],
            },
            {
                code: `export class Transform { readonly device = open();\nget inputChannels() { return this.device.inputChannels; } }`,
                errors: [['forwarded', 2, null]],
            },
            { code: `export class Transform { readonly device = open();\nget channels() { return this.device.inputChannels; } }`, errors: [['forwarded', 2, null]] },
            { code: `export const Transform = { device: open(),\nget channels() { return this.device.inputChannels; } };`, errors: [['forwarded', 2, null]] },
            {
                code: `export class Transform { constructor(readonly device: Device) {}\nget inputChannels() { return this.device.inputChannels; } }`,
                errors: [['forwarded', 2, null]],
            },
            {
                code: `const inputChannels = readChannels();\nexport const transform = { inputChannels, profile: updateProfile() };`,
                output: `export const transform = { inputChannels: readChannels(), profile: updateProfile() };`,
                errors: [['local', 2]],
            },
            {
                code: `const /* external channel order */ inputChannels = readChannels();\nexport const transform = { inputChannels };`,
                errors: [['local', 2, null]],
            },
            {
                code: `const Transform = class {};\nexport const registry = { transform: Transform };`,
                errors: [['local', 2, null]],
            },
            {
                code: `const inputChannels = (prepare(), readChannels());\nexport const transform = { inputChannels };`,
                output: `export const transform = { inputChannels: (prepare(), readChannels()) };`,
                errors: [['local', 2]],
            },
        ],
    },
    'no-dropped-tracer-logger': {
        valid: [
            `import { Logger } from 'effect'; Logger.layer([Logger.consoleJson]);`,
            `import { Logger } from 'effect'; import { OtelTracer } from '@effect/opentelemetry'; const telemetry = OtelTracer.layerGlobal; const consoleOnly = Logger.layer([Logger.consoleJson]); run(telemetry, consoleOnly);`,
            `import { Layer, Logger } from 'effect'; import { NodeSdk } from '@effect/opentelemetry'; Layer.merge(NodeSdk.layer(() => ({ logRecordProcessor })), Logger.layer([Logger.consoleJson]));`,
            `import { Layer, Logger } from 'effect'; import { OtelTracer } from '@effect/opentelemetry'; Layer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson, Logger.tracerLogger]));`,
            `import { Layer, Logger } from 'effect'; import { OtelTracer } from '@effect/opentelemetry'; Layer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson], { mergeWithExisting: true }));`,
            `import { Layer, Logger } from 'effect'; import { OtelTracer } from '@effect/opentelemetry'; Layer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson, ...loggerPlugins]));`,
            `import { Layer, Logger } from 'effect'; import { OtelTracer } from '@effect/opentelemetry'; Layer.mergeAll(OtelTracer.layerGlobal, Logger.layer([]), Logger.layer([Logger.tracerLogger]));`,
        ],
        invalid: [
            {
                code: `import { Layer, Logger } from 'effect';\nimport { OtelTracer } from '@effect/opentelemetry';\nLayer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson]));`,
                errors: [['dropped', 3, [{ messageId: 'dropped', output: `import { Layer, Logger } from 'effect';\nimport { OtelTracer } from '@effect/opentelemetry';\nLayer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson], { mergeWithExisting: true }));` }]]],
            },
            {
                code: `import { Layer, Logger } from 'effect';\nimport { OtlpTracer } from 'effect/observability';\nconst tracer = OtlpTracer.layer(options);\nLogger.layer([]).pipe(Layer.merge(tracer));`,
                errors: [['dropped', 4, [{ messageId: 'dropped', output: `import { Layer, Logger } from 'effect';\nimport { OtlpTracer } from 'effect/observability';\nconst tracer = OtlpTracer.layer(options);\nLogger.layer([], { mergeWithExisting: true }).pipe(Layer.merge(tracer));` }]]],
            },
        ],
    },
    'prefer-tagged-handler': {
        valid: [
            `import { Effect } from 'effect'; Effect.catchIf(e => e._tag !== 'Missing', fail); Effect.catch(e => { switch (e._tag) { case 1: return step; default: return stop; } });`,

            `import { Effect } from 'effect'; Effect.catch(e => e._tag === 10 ? ok : bad); Effect.catch(e => e.kind === 'x' ? fx : log(e._tag === 'y'));`,
            `import { Effect } from 'effect'; Effect.catch(e => log(e._tag === 'Missing')); Effect.catch(e => e._tag === 'Busy' && retryable(e) ? retry : fail(e));`,
            `import { Effect } from 'effect'; Effect.catchIf(e => e._tag === 'Busy' || other._tag === 'Gone', run); Effect.catchIf(e => e._tag === 'A' || e._tag === 'B' && can(e), run); Effect.catchIf(e => e._tag === 1, run);`,
            `import { Effect } from 'effect'; task.pipe(Effect.catchTag('Gone', recover));`,
            `import { Effect } from 'effect'; Effect.catchIf(e => e._tag === 'Read' && e.transient, retry);`,
            `import { Effect } from 'effect'; Effect.catch(e => other._tag === 'Read' ? recover(e) : stop);`,
            `import { Effect } from 'effect'; Effect.catch(e => rows.map(e => e._tag === 'Read'));`,
            `const Effect = external; Effect.catch(e => e._tag === 'Read' ? retry : stop);`,
        ],
        invalid: [
            {
                code: `import { Effect } from 'effect'; Effect.catch(e => e._tag !== 'Busy' ? Effect.fail(e) : retry);\nEffect.catchIf(e => e.reason._tag === 'Busy' || e.reason._tag === 'Stale', retry);`,
                errors: [
                    ['tag', 1],
                    ['reason', 2],
                ],
            },

            { code: `import { Effect } from 'effect'; Effect.catchIf(job, e => e._tag === 'Busy' || 'Gone' === e._tag || e._tag === 'Lost', retry);`, errors: [['tag', 1]] },
            { code: `import { Effect as Fx } from 'effect'; Fx.catch(e => e._tag === 'Read' ? retry : Fx.fail(e));`, errors: [['tag', 1]] },
            { code: `import { catchIf } from 'effect/Effect'; catchIf(e => 'Read' === e['_tag'], retry);`, errors: [['tag', 1]] },
            { code: `import { Effect } from 'effect'; Effect.catch(task, e => e.reason._tag === 'Busy' ? retry : stop);`, errors: [['reason', 1]] },
            { code: `import * as Fx from 'effect/Effect'; Fx.catch(({ reason }) => { switch (reason._tag) { case 'Busy': return retry; } });`, errors: [['reason', 1]] },
        ],
    },
    'prefer-tagged-union': {
        valid: [
            `import { Schema as S } from 'effect'; S.Union([S.TaggedStruct('A', { kind: S.Literal('one') }), S.TaggedStruct('B', { kind: S.Literal('two') })]).pipe(S.toTaggedUnion('kind'));`,
            `import { Schema as S } from 'effect'; S.Union([S.TaggedStruct('A', {}), S.TaggedStruct('B', {})]).mapMembers(map);`,
            `import { Schema as S } from 'effect'; const Fill = S.Union([S.TaggedStruct('A', {}), S.TaggedStruct('B', {})]); S.Union([Fill, branch]).pipe(S.toTaggedUnion('_tag')); const cases = S.Union([S.TaggedStruct('X', {}), S.TaggedStruct('Y', {})]).members;`,
            `import { Schema as S } from 'effect'; S.Union([S.TaggedStruct('A', {}), S.TaggedStruct('A', { x: S.String })]); S.Union([S.TaggedStruct('A', {}), other]); S.Union([S.TaggedStruct('A', {}), S.TaggedStruct('B', {})], { mode: 'oneOf' }); type Wire = { _tag: 'A' } | { _tag: 'B' };`,
            `import { Schema } from 'effect'; const State = Schema.TaggedUnion({ Idle: {} }); const x = State.cases.Idle.make({}); State.guards.Idle(x);`,
            `import { Schema, Match } from 'effect'; const State = Schema.TaggedUnion({ Idle: {} }); Match.when({ _tag: 'Idle' }, done); const raw = { _tag: 'Idle' };`,
            `const State = other.TaggedUnion({ Idle: {} }); const x: typeof State.Type = { _tag: 'Idle' };`,
            `import { Data } from 'effect'; type State = Data.TaggedEnum<{ Idle: {} }>; const Cases = Data.taggedEnum<State>(); function read(s: State, Cases: Other) { return s._tag === 'Idle'; }`,
            `import { Schema } from 'effect'; const State = Schema.TaggedUnion({ Idle: {} }); function read(s: typeof State.Type) { const State = fake; return s._tag === 'Idle'; }`,
            `import { Schema } from 'effect'; const State = Schema.TaggedUnion({ Idle: {} }); const isIdle = (s: Other) => s._tag === 'Idle';`,
        ],
        invalid: [
            {
                code: `import { Schema as S } from 'effect';\nconst Event = S.Union([S.TaggedStruct('Read', { id: S.Number }), S.TaggedStruct('Write', {})]);\ntype Result = { readonly '_tag': 'Left'; readonly value: number } | { readonly _tag: 'Right' };`,
                output: `import { Schema as S } from 'effect';\nconst Event = S.TaggedUnion({ Read: { id: S.Number }, Write: {} });\ntype Result = { readonly '_tag': 'Left'; readonly value: number } | { readonly _tag: 'Right' };`,
                errors: [
                    ['schema', 2],
                    ['data', 3],
                ],
            },
            {
                code: `import { Schema } from 'effect'; const State = Schema.TaggedUnion({ Idle: {} }); const x = { _tag: 'Idle' } satisfies typeof State.Type;`,
                errors: [['construct', 1, [{ messageId: 'construct', output: `import { Schema } from 'effect'; const State = Schema.TaggedUnion({ Idle: {} }); const x = State.cases['Idle'].make({}) satisfies typeof State.Type;` }]]],
            },
            {
                code: `import { Schema } from 'effect'; const State = Schema.TaggedUnion({ Idle: {} }); const fresh = (): typeof State.Type => ({ _tag: 'Idle' });`,
                errors: [['construct', 1, [{ messageId: 'construct', output: `import { Schema } from 'effect'; const State = Schema.TaggedUnion({ Idle: {} }); const fresh = (): typeof State.Type => (State.cases['Idle'].make({}));` }]]],
            },
            {
                code: `import { Schema } from 'effect'; const State = Schema.TaggedUnion({ Idle: {} }); function fresh(): typeof State.Type { return { _tag: 'Idle' }; }`,
                errors: [['construct', 1, [{ messageId: 'construct', output: `import { Schema } from 'effect'; const State = Schema.TaggedUnion({ Idle: {} }); function fresh(): typeof State.Type { return State.cases['Idle'].make({}); }` }]]],
            },
            {
                code: `import { Schema } from 'effect'; const State = Schema.TaggedUnion({ Idle: {} }); const x: typeof State.Type = { _tag: 'Idle' };`,
                errors: [['construct', 1, [{ messageId: 'construct', output: `import { Schema } from 'effect'; const State = Schema.TaggedUnion({ Idle: {} }); const x: typeof State.Type = State.cases['Idle'].make({});` }]]],
            },
            {
                code: `import { TaggedUnion } from 'effect/Schema'; const State = TaggedUnion({ Idle: {} }); const ready = (s: typeof State.Type) => 'Idle' !== s['_tag'];`,
                errors: [['guard', 1, [{ messageId: 'guard', output: `import { TaggedUnion } from 'effect/Schema'; const State = TaggedUnion({ Idle: {} }); const ready = (s: typeof State.Type) => !State.guards['Idle'](s);` }]]],
            },
            {
                code: `import { Data } from 'effect'; type Event = Data.TaggedEnum<{ Sent: {} }>; const Events = Data.taggedEnum<Event>(); const sent: Event = { _tag: 'Sent' };`,
                errors: [['construct', 1, [{ messageId: 'construct', output: `import { Data } from 'effect'; type Event = Data.TaggedEnum<{ Sent: {} }>; const Events = Data.taggedEnum<Event>(); const sent: Event = Events['Sent']();` }]]],
            },
            { code: `import { Schema } from 'effect'; const State = Schema.TaggedUnion({ Idle: {} }); function read(s: typeof State.Type) { switch (s._tag) { case 'Idle': return 1; } }`, errors: [['guard', 1]] },
        ],
    },
    'prefer-service-layer': {
        valid: [
            `import { Context, Layer } from 'effect'; class Job extends Context.Service<Job, Shape>()('Job') { static Live = Layer.build(owned); static Test = this.Live; }`,
            `import { Context, Layer } from 'effect'; class Logger extends Context.Service<Logger, Shape>()('Logger') { static Live = 'production'; static Test = Logger.Live; static Fake = Layer.succeed(Logger, fake); }`,
            `import { Effect, Layer, ManagedRuntime, Context } from 'effect'; import { makeStore } from './adapter'; class Store extends Context.Service<Store, Shape>()('Store') { static layer = Layer.succeed(Store, live); static Test = Layer.succeed(Store, fake); } Layer.unwrap(Effect.gen(function* () {return Layer.succeed(Store)(makeStore(host));})).pipe(ManagedRuntime.make);`,
            `import { Context, Layer } from 'effect'; class Service extends Context.Service<Service, Shape>()('Service') { static layer = Layer.succeed(Service, live); static Test = Other.layer; static mock = () => this.layer.pipe(Layer.provide(fake)); } class Other { static Live = 1; static Test = Other.Live; }`,
            `import { Layer } from '@effect/other'; import { makeStore } from './store'; Layer.effect(Store, makeStore());`,
            `import { Layer } from 'effect'; import { makeItem } from './items'; Layer.succeed(Factory, makeItem);`,
            `import { Effect } from 'effect'; import { makeList } from '#/list'; Effect.succeed(makeList());`,
            `import { Layer } from 'effect'; import { makeStore } from 'library'; Layer.effect(Store, makeStore());`,
            `import { makeStore } from './store'; const build = Layer.effect(Store, makeStore());`,
        ],
        invalid: [
            { code: `import { Layer } from 'effect'; class Cache { static Live: Layer.Layer<Cache> = build(); static Stub = Cache.Live; }`, errors: [['alias', 1]] },

            { code: `import { Layer, ManagedRuntime } from 'effect'; import { makeStore } from './store'; ManagedRuntime.make(Layer.succeed(Factory, () => Layer.sync(Store, makeStore)));`, errors: [['layer', 1]] },
            {
                code: `import { Layer } from 'effect'; class Database { static layer = Layer.effect(Db, open).pipe(Layer.provide(deps)); static Fake = () => this.layer; }\nclass Cache { static Live = build(); static Stub: Layer.Layer<Cache> = Cache.Live; }`,
                errors: [
                    ['alias', 1],
                    ['alias', 2],
                ],
            },
            {
                code: `import { Context as C, Layer } from 'effect'; class Store extends C.Service<Store, Shape>()('Store') {\nstatic Live = Layer.succeed(Store, live);\nstatic Test = Store.Live;\nstatic layerMock = () => this.Live;\n}`,
                errors: [
                    ['alias', 3],
                    ['alias', 4],
                ],
            },
            { code: `import { Layer } from 'effect'; import { makeStore } from './store'; Layer.sync(Store, makeStore);`, errors: [['layer', 1]] },
            { code: `import { Layer } from 'effect'; import { makeStore as connect } from './store'; Layer.effect(Store, connect(config));`, errors: [['layer', 1]] },
            { code: `import { Effect } from 'effect'; import { makeCache } from '#/cache'; Effect.provideServiceEffect(Cache, makeCache());`, errors: [['layer', 1]] },
            { code: `import { Layer } from 'effect'; import { makeCache } from '#/cache'; Layer.succeed(Cache)(makeCache(config));`, errors: [['layer', 1]] },
        ],
    },
    'prefer-effect-fn': {
        valid: [
            `import { Effect } from 'effect'; const run = (parent) => Effect.gen(function* () {yield* job;}).pipe(Effect.withSpan('job', { parent })); const weak = (name) => Effect.gen(function* () {yield* job;}).pipe(Effect.withSpan(name));`,
            `import { Effect } from 'effect'; const step = Effect.gen(function* () { yield* read; }).pipe(Effect.withSpan('once')); const run = name => step.pipe(Effect.withSpan(name)); const start = () => Effect.gen(function* () { yield* open; }).pipe(Effect.withSpan('open'), Effect.retry(policy));`,
        ],
        invalid: [
            {
                code: `import { Effect as Fx } from 'effect';\nconst read = id => Fx.gen(function* () { return yield* find(id); }).pipe(Fx.scoped, Fx.withSpan('read', { attributes: { id } }));\nfunction send() { return Fx.withSpan(Fx.gen(function* () { yield* io; }), 'send'); }\nconst parse = text => Fx.gen(function* () { return yield* read(text); }).pipe(Fx.map(decode), Fx.withSpan('parse'));`,
                output: `import { Effect as Fx } from 'effect';\nconst read = id => Fx.gen(function* () { return yield* find(id); }).pipe(Fx.scoped, Fx.withSpan('read', { attributes: { id } }));\nfunction send() { return Fx.withSpan(Fx.gen(function* () { yield* io; }), 'send'); }\nconst parse = Fx.fn('parse')(function* (text) { return yield* read(text); }, Fx.map(decode));`,
                errors: [
                    ['span', 2],
                    ['span', 3],
                    ['span', 4],
                ],
            },
        ],
    },
    'prefer-effect-match': {
        valid: [`const width = (n) => n === 2 ? 4 : 8;`, `const label = (a, b) => a === 1 ? 'x' : b === 2 ? 'y' : 'z';`, `const label = next() === 1 ? 'x' : next() === 2 ? 'y' : 'z';`],
        invalid: [
            { code: `const width = (n) => n === 2 ? 4 : 3 === n ? 8 : 16;`, errors: [['dispatch', 1]] },
            { code: `const label = (row) => row.kind === 'a' ? x : row.kind === 'b' ? y : row.kind === 'c' ? z : w;`, errors: [['dispatch', 1]] },
        ],
    },
    'no-tagged-enum-copy': {
        valid: [
            `import { Data } from 'effect'; const { Open, Closed, $match } = Data.taggedEnum<State>(); const copy = { ...Open({}) };`,
            `import { taggedEnum } from 'effect/Data'; const cases = taggedEnum(); const named = { Start: cases.Start }; Object.assign(cases);`,
            `import { Data } from 'effect'; const cases = Data.taggedEnum(); function read(Object) { return Object.keys(cases); }`,
            `import { Data } from '@effect/other'; const names = { ...Data.taggedEnum() };`,
            `import { Data } from 'effect'; const cases = Data.taggedEnum(); function use(cases) { return { ...cases }; }`,
            `import { Data } from 'effect'; const cases = Data.taggedEnum(); Object.assign(cases, {}, null, undefined);`,
            `import { Data } from 'effect'; const cases = Data.taggedEnum(); let source = cases; source = { Open }; const copy = { ...source };`,
            `import { Data } from 'effect'; const cases = Data.taggedEnum(); const definition = { value: handler }; Object.defineProperty(other, 'handle', definition);`,
        ],
        invalid: [
            { code: `import { Data } from 'effect'; const copy = { ...Data.taggedEnum<State>() };`, errors: [['copy', 1]] },
            { code: `import { taggedEnum as make } from 'effect/Data'; const cases = make<State>(); const names = cases; const { Open, ...others } = names;`, errors: [['copy', 1]] },
            {
                code: `import * as Data from 'effect/Data'; const cases = Data.taggedEnum<State>(); Object.assign({}, cases); Object.assign(cases, helpers);`,
                errors: [
                    ['copy', 1],
                    ['overwrite', 1],
                ],
            },
            {
                code: `import * as E from 'effect'; const cases = E.Data.taggedEnum<State>(); globalThis.Object['entries'](cases); Reflect.ownKeys(cases);`,
                errors: [
                    ['copy', 1],
                    ['copy', 1],
                ],
            },
            { code: `import { Data } from 'effect'; const cases = Data.taggedEnum<State>(); ({ ...others } = cases);`, errors: [['copy', 1]] },
            { code: `import { Data } from 'effect';\nlet cases = Data.taggedEnum<State>();\nObject.keys(cases);`, errors: [['copy', 3]] },
            { code: `import { Data } from 'effect';\nconst extended = Data.taggedEnum<State>() as Handlers;\nextended.handle = handler;`, errors: [['overwrite', 3]] },
            { code: `import { Data } from 'effect';\nconst cases = Data.taggedEnum<State>();\nObject.defineProperty(cases, 'handle', { value: handler });`, errors: [['overwrite', 3]] },
            { code: `import { Data } from 'effect';\nconst cases = Data.taggedEnum<State>();\nReflect.defineProperty(cases, 'handle', { value: handler });`, errors: [['overwrite', 3]] },
        ],
    },
    'prefer-schema-tag': {
        valid: [
            `import { Schema, Effect } from 'effect'; Schema.Literal('A').pipe(Schema.withDecodingDefaultKey(Effect.succeed('A')));`,
            `import { Schema, Effect } from 'effect'; Schema.Literal(value()).pipe(Schema.withConstructorDefault(Effect.succeed(value())));`,
            `import { Schema, Effect } from 'effect'; Schema.Literal(0).pipe(Schema.withConstructorDefault(Effect.succeed(-0)));`,
            `import { Schema, Effect } from 'effect'; Schema.Literal('A').pipe(customize, Schema.withConstructorDefault(Effect.succeed('A')));`,
            `import { Schema } from 'effect'; Schema.Literal(true).pipe(Schema.withConstructorDefault(Effect.succeed(true)));`,
            `import { Schema, Effect } from '@effect/other'; Schema.Literal('A').pipe(Schema.withConstructorDefault(Effect.succeed('A')));`,
            `import { Schema } from 'effect'; import { Effect } from '@effect/other'; Schema.Literal('A').pipe(Schema.withConstructorDefault(Effect.succeed('A')));`,
            `import { Schema, Effect } from 'effect'; Schema.Literal(1n).pipe(Schema.withConstructorDefault(Effect.succeed(1)));`,
        ],
        invalid: [
            { code: `import { Schema, Effect } from 'effect'; Schema.Literal('A').pipe(Schema.withConstructorDefault(Effect.succeed('A' as const)));`, output: `import { Schema } from 'effect'; Schema.tag('A');`, errors: [['tag', 1]] },
            {
                code: `import { pipe } from 'effect'; import { Literal, withConstructorDefault } from 'effect/Schema'; import { succeed } from 'effect/Effect'; const value = 5; pipe(Literal(value), withConstructorDefault(succeed(5)), map);`,
                output: `import { Schema, pipe } from 'effect';   const value = 5; pipe(Schema.tag(value), map);`,
                errors: [['tag', 1]],
            },
            {
                code: `import { Schema, Effect } from 'effect'; Schema.Literal(1).pipe(Schema.withDecodingDefaultKey(Effect.succeed(1)), Schema.withConstructorDefault(Effect.succeed(1 as const)));`,
                output: `import { Schema, Effect } from 'effect'; Schema.withDecodingDefaultKey(Schema.tag(1), Effect.succeed(1));`,
                errors: [['tag', 1]],
            },
            { code: `import { Schema, Effect } from 'effect';\nSchema.withConstructorDefault(Effect.succeed('A' as const))(Schema.Literal('A'));`, output: `import { Schema } from 'effect';\nSchema.tag('A');`, errors: [['tag', 2]] },
            { code: `import { Schema, Effect } from 'effect';\nconst version = 0x10n;\nSchema.Literal(version).pipe(Schema.withConstructorDefault(Effect.succeed(16n)));`, output: `import { Schema } from 'effect';\nconst version = 0x10n;\nSchema.tag(version);`, errors: [['tag', 3]] },
        ],
    },
    'no-eager-acquire': {
        valid: [
            `import { Effect } from 'effect'; const open = Effect.sync(() => new WebSocket(endpoint)); function x(WebSocket) { return Effect.succeed(new WebSocket(arg)); }`,
            `import { Effect } from 'effect'; const capture = (host) => Effect.acquireRelease(Effect.succeed(host), detach);`,
            `import { Effect } from 'effect'; Effect.acquireUseRelease(Effect.sync(() => new Session()), use, close);`,
            `import { Effect } from 'effect'; Effect.acquireRelease(Effect.succeed(host.client), detach);`,
            `import { Effect } from 'effect'; const connect = (Effect) => Effect.acquireRelease(Effect.succeed(new Session()), close);`,
            `import { Effect } from 'effect'; Effect.acquireRelease(Effect.succeed(shared.lookup()), release);`,
            `import { Effect } from 'effect'; Effect.acquireRelease(Effect.succeed(new URL(address)), record);`,
            `import { Effect } from 'effect'; const scope = (Worker) => Effect.acquireRelease(Effect.succeed(new Worker(metadata)), detach);`,
            `import { Effect } from 'effect'; import { open } from 'node:fs/promises'; Effect.acquireDisposable(Effect.promise(() => open(path)));`,
        ],
        invalid: [
            { code: `import { Effect } from 'effect'; Effect.succeed(new WebSocket(endpoint));`, errors: [['escape', 1]] },
            {
                code: `import { Effect } from 'effect';\nEffect.acquireRelease(Effect.succeed(new Worker(url)), terminate);\nconst worker = new Worker(url);\nEffect.acquireUseRelease(Effect.sync(() => worker), dispatch, terminate);`,
                errors: [
                    ['eager', 2, [{ messageId: 'eager', output: `import { Effect } from 'effect';\nEffect.acquireRelease(Effect.sync(() => new Worker(url)), terminate);\nconst worker = new Worker(url);\nEffect.acquireUseRelease(Effect.sync(() => worker), dispatch, terminate);` }]],
                    ['eager', 4],
                ],
            },
            {
                code: `import { acquireRelease, succeed } from 'effect/Effect';\nimport { openSync as fd } from 'node:fs';\nconst alreadyOpen = succeed(fd(path, 'r'));\nacquireRelease(alreadyOpen, close);`,
                errors: [['eager', 3, [{ messageId: 'eager', output: `import * as Effect from 'effect/Effect';\nimport { acquireRelease } from 'effect/Effect';\nimport { openSync as fd } from 'node:fs';\nconst alreadyOpen = Effect.sync(() => fd(path, 'r'));\nacquireRelease(alreadyOpen, close);` }]]],
            },
            {
                code: `import { Effect } from 'effect';\nimport { Worker as Thread } from 'node:worker_threads';\nconst started = new Thread(file);\nconst held = started;\nconst acquire = Effect.succeed(held);\nconst initial = acquire;\nEffect.acquireRelease(initial, terminate);`,
                errors: [['eager', 5]],
            },
            {
                code: `import { Effect } from 'effect';\nimport { open } from 'node:fs/promises';\nconst opening = open(path);\nEffect.acquireDisposable(Effect.tryPromise({ try: () => opening, catch: wrap }));`,
                errors: [['eager', 4]],
            },
        ],
    },
    'no-error-alias-in-failure': {
        valid: [`import { Effect } from 'effect'; const err = new Error('bad'); Effect.die(err); Effect.fail(new Error('native rule')); Effect.fail(MyError.make({ cause: err })); function run(Error) { const e = new Error(); return Effect.fail(e); }`],
        invalid: [
            {
                code: `import { Effect as Fx } from 'effect'; const reason = new Error('missing'); Fx.fail(reason);\nconst build = globalThis.Error; Fx.fail(new build(message));`,
                errors: [
                    ['error', 1],
                    ['error', 2],
                ],
            },
        ],
    },
    'no-field-in-log-message': {
        valid: [
            `import { Effect } from '@effect/adapter'; import { Array } from 'effect'; Effect.logInfo({ value }); Array.groupBy(rows, console.log);`,

            `import { Effect } from 'effect'; Effect.matchEffect({ onSuccess: e => Effect.logInfo(e), onFailure: fail });`,
            `import { Effect, Cause } from 'effect'; Effect.tapCause(cause => Effect.logWarning('failed', cause)); Effect.catch(error => Effect.logError('failed', Cause.fail(error))); Effect.tapError(e => other(e, Effect.logInfo(message)));`,
            `import { Array, Console } from 'effect'; Array.reduce(xs, Console.log, f); Array.reduce(Console.log, f); [1].reduce(f, Console.log); [1].findIndex(f, console.log);`,
            `import { Effect, Console, Option } from 'effect'; Effect.flatMap(task, Console.log); Option.map(value, Effect.logInfo); topic.forEach(Console.log); [1].map(f, Console.log); function run(Console) { return Effect.forEach(xs, Console.log); }`,
            `import { Effect } from 'effect'; Effect.logInfo('started', cause);`,
        ],
        invalid: [
            {
                code: `import { Effect, Console, Array } from 'effect'; Effect.findFirst(xs, Console.log);\nArray.takeWhile(console.log);\nEffect.tapErrorTag('Failed', e => Effect.logError(e));\nEffect.catchTags({ Failed: e => Effect.logWarning('load', e) });`,
                errors: [
                    [
                        'index',
                        1,
                        [{ messageId: 'index', output: `import { Effect, Console, Array } from 'effect'; Effect.findFirst(xs, (item) => Console.log(item));\nArray.takeWhile(console.log);\nEffect.tapErrorTag('Failed', e => Effect.logError(e));\nEffect.catchTags({ Failed: e => Effect.logWarning('load', e) });` }],
                    ],
                    [
                        'index',
                        2,
                        [{ messageId: 'index', output: `import { Effect, Console, Array } from 'effect'; Effect.findFirst(xs, Console.log);\nArray.takeWhile((item) => console.log(item));\nEffect.tapErrorTag('Failed', e => Effect.logError(e));\nEffect.catchTags({ Failed: e => Effect.logWarning('load', e) });` }],
                    ],
                    [
                        'failure',
                        3,
                        [{ messageId: 'failure', output: `import { Array, Cause, Console, Effect } from 'effect'; Effect.findFirst(xs, Console.log);\nArray.takeWhile(console.log);\nEffect.tapErrorTag('Failed', e => Effect.logError(Cause.fail(e)));\nEffect.catchTags({ Failed: e => Effect.logWarning('load', e) });` }],
                    ],
                    [
                        'failure',
                        4,
                        [{ messageId: 'failure', output: `import { Array, Cause, Console, Effect } from 'effect'; Effect.findFirst(xs, Console.log);\nArray.takeWhile(console.log);\nEffect.tapErrorTag('Failed', e => Effect.logError(e));\nEffect.catchTags({ Failed: e => Effect.logWarning('load', Cause.fail(e)) });` }],
                    ],
                ],
            },

            {
                code: `import { Effect } from 'effect'; Effect.tapError((failure) => Effect.logWarning('load failed', failure));\nEffect.matchEffect({ onFailure: e => Effect.logError(e), onSuccess: done });`,
                errors: [
                    ['failure', 1, [{ messageId: 'failure', output: `import { Cause, Effect } from 'effect'; Effect.tapError((failure) => Effect.logWarning('load failed', Cause.fail(failure)));\nEffect.matchEffect({ onFailure: e => Effect.logError(e), onSuccess: done });` }]],
                    ['failure', 2, [{ messageId: 'failure', output: `import { Cause, Effect } from 'effect'; Effect.tapError((failure) => Effect.logWarning('load failed', failure));\nEffect.matchEffect({ onFailure: e => Effect.logError(Cause.fail(e)), onSuccess: done });` }]],
                ],
            },
            {
                code: `import { Array, Console, pipe } from 'effect';\nArray.reduce(xs, seed, Console.log);\npipe(xs, Array.reduceRight(seed, Console.warn));\n[1].reduce(console.info, 0);\nArray.every(xs, console.log);\n[1,2].findLastIndex(console.warn);`,
                errors: [
                    ['reduce', 2],
                    ['reduce', 3],
                    ['reduce', 4],
                    ['index', 5, [{ messageId: 'index', output: `import { Array, Console, pipe } from 'effect';\nArray.reduce(xs, seed, Console.log);\npipe(xs, Array.reduceRight(seed, Console.warn));\n[1].reduce(console.info, 0);\nArray.every(xs, (item) => console.log(item));\n[1,2].findLastIndex(console.warn);` }]],
                    ['index', 6, [{ messageId: 'index', output: `import { Array, Console, pipe } from 'effect';\nArray.reduce(xs, seed, Console.log);\npipe(xs, Array.reduceRight(seed, Console.warn));\n[1].reduce(console.info, 0);\nArray.every(xs, console.log);\n[1,2].findLastIndex((item) => console.warn(item));` }]],
                ],
            },
            {
                code: `import { Effect as Fx, Console, Array, pipe } from 'effect';\nFx.forEach(lines, Console.log, { discard: true });\npipe(lines, Fx.forEach(Fx.logInfo, opts));\nconst emit = Console.warn; Array.map(rows, emit);\n[1, 2].forEach(console.log);`,
                errors: [
                    [
                        'index',
                        2,
                        [{ messageId: 'index', output: `import { Effect as Fx, Console, Array, pipe } from 'effect';\nFx.forEach(lines, (item) => Console.log(item), { discard: true });\npipe(lines, Fx.forEach(Fx.logInfo, opts));\nconst emit = Console.warn; Array.map(rows, emit);\n[1, 2].forEach(console.log);` }],
                    ],
                    [
                        'index',
                        3,
                        [{ messageId: 'index', output: `import { Effect as Fx, Console, Array, pipe } from 'effect';\nFx.forEach(lines, Console.log, { discard: true });\npipe(lines, Fx.forEach((item) => Fx.logInfo(item), opts));\nconst emit = Console.warn; Array.map(rows, emit);\n[1, 2].forEach(console.log);` }],
                    ],
                    [
                        'index',
                        4,
                        [{ messageId: 'index', output: `import { Effect as Fx, Console, Array, pipe } from 'effect';\nFx.forEach(lines, Console.log, { discard: true });\npipe(lines, Fx.forEach(Fx.logInfo, opts));\nconst emit = Console.warn; Array.map(rows, (item) => emit(item));\n[1, 2].forEach(console.log);` }],
                    ],
                    [
                        'index',
                        5,
                        [{ messageId: 'index', output: `import { Effect as Fx, Console, Array, pipe } from 'effect';\nFx.forEach(lines, Console.log, { discard: true });\npipe(lines, Fx.forEach(Fx.logInfo, opts));\nconst emit = Console.warn; Array.map(rows, emit);\n[1, 2].forEach((item) => console.log(item));` }],
                    ],
                ],
            },
            { code: `import { Effect } from 'effect';\nEffect.logInfo('started', { port });`, errors: [['field', 2]] },
        ],
    },
    'no-fold-over-run-collect': {
        valid: [
            `import { Effect, Stream } from 'effect'; Effect.map(Stream.runCollect(s), (rows) => rows.map(read));`,
            `import { Stream } from 'effect'; import { Buffer } from 'node:buffer'; function* f() { return Buffer.from(yield* Stream.runCollect(s)); }`,
            `import { Stream } from 'effect'; function* f(Array) { return Array.from(yield* Stream.runCollect(s)); }`,
            `import { Stream } from 'effect'; Stream.tick(0).pipe(Stream.take(10), Stream.runCollect);`,
            `import { Schedule, Stream } from 'effect'; Stream.make(1).pipe(Stream.repeat(Schedule.recurs(3)), Stream.runCollect);`,
            `import { Stream } from 'effect'; Stream.fromQueue(queue).pipe(Stream.runCollect);`,
            `import { Stream } from 'effect'; Stream.fromEventListener(target, 'change', { once: true }).pipe(Stream.runCollect);`,
            `import { Stream } from 'effect'; Stream.runCollect(Stream.timeout(Stream.tick(1000), 50));`,
            `import { Stream } from 'effect'; const ticks = Stream.tick(10); function f(ticks) { return Stream.runCollect(ticks); }`,
            `import { Stream } from 'effect'; const options = { once: false }; start(options); Stream.fromEventListener(target, 'change', options).pipe(Stream.runCollect);`,
            `import { Effect, Stream } from 'effect'; Stream.tick(0).pipe(Stream.runCollect, Effect.timeout(10));`,
            `import { Effect, Stream } from 'effect'; Effect.timeout(10)(Stream.runCollect(Stream.tick(0)));`,
            `import { Effect, Stream } from 'effect'; const short = Effect.timeout(10); short(Stream.runCollect(Stream.tick(0)));`,
            `import { Effect, Stream } from 'effect'; Effect.race(Effect.succeed([]), Stream.runCollect(Stream.tick(10)));`,
            `import { Effect, Stream } from 'effect'; Stream.tick(0).pipe(Stream.runCollect, Effect.raceFirst(Effect.fail('closed')));`,
        ],
        invalid: [
            {
                code: `import { Stream, Schedule } from 'effect';\nStream.fromSchedule(Schedule.spaced('1 second')).pipe(Stream.runCollect);\nStream.make(1).pipe(Stream.repeat(Schedule.fixed(100)), Stream.runCollect);`,
                errors: [
                    ['unbounded', 2],
                    ['unbounded', 3],
                ],
            },
            {
                code: `import { Array, Effect, Stream } from 'effect';\nEffect.map(Stream.runCollect(s), (rows) => rows.length);\ns.pipe(Stream.runCollect, Effect.map(Array.join('')));\nfunction* f() { return [...(yield* Stream.runCollect(s))]; }`,
                output: `import { Array, Effect, Stream } from 'effect';\nStream.runCount(s);\ns.pipe(Stream.runCollect, Effect.map(Array.join('')));\nfunction* f() { return yield* Stream.runCollect(s); }`,
                errors: [
                    ['folded', 2],
                    ['folded', 3],
                    ['copied', 4],
                ],
            },
            {
                code: `import { Stream as S, pipe } from 'effect';\nconst ticks = S.tick(10);\npipe(ticks, S.map(read), S.take(Infinity), S.runCollect);\nS.runCollect(S.take(S.iterate(1, next), Number.POSITIVE_INFINITY));\nS.fromEventListener(target, 'change').pipe(S.takeWhile(() => true), S.runCollect);\nfunction* f() { return Array.from(yield* rows.pipe(S.runCollect)); }`,
                output: `import { Stream as S, pipe } from 'effect';\nconst ticks = S.tick(10);\npipe(ticks, S.map(read), S.take(Infinity), S.runCollect);\nS.runCollect(S.take(S.iterate(1, next), Number.POSITIVE_INFINITY));\nS.fromEventListener(target, 'change').pipe(S.takeWhile(() => true), S.runCollect);\nfunction* f() { return yield* rows.pipe(S.runCollect); }`,
                errors: [
                    ['unbounded', 3],
                    ['unbounded', 4],
                    ['unbounded', 5],
                    ['copied', 6],
                ],
            },
            {
                code: `import { Duration, Effect, Schedule, Stream } from 'effect';\nStream.make(1).pipe(Stream.forever, Stream.runCollect);\nStream.runCollect(Stream.repeat(Stream.succeed(1), Schedule.forever));\nStream.fromSchedule(Schedule.forever).pipe(Stream.runCollect, Effect.timeout(Duration.infinity));`,
                errors: [
                    ['unbounded', 2],
                    ['unbounded', 3],
                    ['unbounded', 4],
                ],
            },
            {
                code: `import { Duration, Effect, Schedule, Stream } from 'effect';\nconst continuous = Schedule.forever;\nconst schedule = continuous;\nStream.runCollect(Stream.fromSchedule(schedule));\nStream.succeed(1).pipe(Stream.map(read), Stream.forever, Stream.runCollect);\nEffect.timeout(Duration.infinity)(Stream.runCollect(Stream.tick(0)));\nEffect.race(Stream.runCollect(Stream.tick(0)), Effect.never);`,
                errors: [
                    ['unbounded', 4],
                    ['unbounded', 5],
                    ['unbounded', 6],
                    ['unbounded', 7],
                ],
            },
            {
                code: `import { Effect, Schedule, Stream } from 'effect';\nStream.runCollect(Stream.repeat(Stream.tick(10), Schedule.recurs(1)));\nStream.tick(10).pipe(Stream.runCollect, Effect.race(Effect.fail('closed')));\nEffect.timeout(Effect.uninterruptible(Stream.runCollect(Stream.never)), 50);\nStream.tick(10).pipe(Stream.runCollect, Effect.raceFirst(Effect.sleep(Infinity)));`,
                errors: [
                    ['unbounded', 2],
                    ['unbounded', 3],
                    ['unbounded', 4],
                    ['unbounded', 5],
                ],
            },
        ],
    },
    'no-ignored-exit-code': {
        valid: [`import { ChildProcessSpawner } from 'effect/process'; function* f() { const spawner = yield* ChildProcessSpawner.ChildProcessSpawner; yield* spawner.exitCode(command); }`],
        invalid: [
            {
                code: `import { ChildProcessSpawner } from 'effect/process';\nfunction* f() { const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;\nyield* spawner.string(command); }\nconst a = ChildProcessSpawner.ChildProcessSpawner.use((spawner) =>\nspawner.lines(command));\nfunction* g() {\nconst { string } = yield* ChildProcessSpawner.ChildProcessSpawner; }`,
                errors: [
                    ['ignored', 3],
                    ['ignored', 5],
                    ['ignored', 7],
                ],
            },
        ],
    },
    'no-immediately-closed-fork': {
        valid: [
            `import { Effect, Fiber } from 'effect'; Effect.scoped(Effect.flatMap(Effect.forkScoped(work), Fiber.join));`,
            `import { Effect } from 'effect'; Effect.scoped(Effect.forkScoped(work, { startImmediately: true }));`,
            `import { Effect } from 'effect'; work.pipe(Effect.forkScoped({ uninterruptible: 'inherit' }), Effect.scoped);`,
            `import { Effect } from 'effect'; work.pipe(Effect.forkScoped({ startImmediately: false, ...options }), Effect.scoped);`,
            `import { Effect } from 'effect'; Effect.scoped(Effect.forkDetach(work));`,
            `import { Effect } from 'effect'; run((Effect) => Effect.scoped(Effect.forkScoped(work)));`,
            `import { Effect } from 'effect'; Effect.scoped(Effect.gen(function* () { yield* Effect.forkScoped(background); yield* use(background); }));`,
            `import { Effect } from 'effect'; Effect.scoped(Effect.forkScoped({ startImmediately: false }));`,
            `import { Effect } from 'effect'; custom.pipe(Effect.forkScoped, Effect.scoped);`,
            `import { Effect } from 'effect'; Effect.succeed(1).pipe(Effect.forkScoped({ get startImmediately() { return false; } }), Effect.scoped);`,
            `import { Effect, Fiber } from 'effect'; const open = Effect.forkScoped(work); keep(open); Effect.scoped(Effect.flatMap(open, Fiber.join));`,
        ],
        invalid: [
            { code: `import { Effect } from 'effect';\nEffect.scoped(Effect.forkScoped(work));`, errors: [['closed', 2]] },
            { code: `import { Effect, pipe } from 'effect';\npipe(work, Effect.forkScoped({ uninterruptible: false }), Effect.scoped);`, errors: [['closed', 2]] },
            { code: `import { forkScoped, scoped, sync } from 'effect/Effect';\nsync(run).pipe(forkScoped, scoped);`, errors: [['closed', 2]] },
            { code: `import * as FX from 'effect/Effect';\nFX.scoped(FX.forkScoped({ startImmediately: false })(work));`, errors: [['closed', 2]] },
            { code: `import { Effect } from 'effect';\nEffect.scoped(Effect.asVoid(Effect.forkScoped(work, undefined)));`, errors: [['closed', 2]] },
            { code: `import { Effect, Stream } from 'effect';\nconst options = { startImmediately: false } as const;\nStream.runDrain(events).pipe(Effect.forkScoped(options), Effect.as([]), Effect.scoped);`, errors: [['closed', 3]] },
            { code: `import { Effect } from 'effect';\nconst opened = Effect.forkScoped(work);\nEffect.scoped(Effect.as(opened, 0));`, errors: [['closed', 2]] },
        ],
    },
    'no-ineffective-retry-limit': {
        valid: [
            `import { Effect, Schedule } from 'effect'; Effect.retry(work, Schedule.forever);`,
            `import { Effect, Schedule } from 'effect'; Effect.retry(work, { schedule: Schedule.spaced(100), times: 3 });`,
            `import { Duration, Effect, Schedule } from 'effect'; work.pipe(Effect.retry(Schedule.spaced(10).pipe(Schedule.upTo({ duration: Duration.infinity, times: 5 }))));`,
            `import { Effect, Schedule } from 'effect'; Effect.retryOrElse(work, Schedule.max([Schedule.forever, Schedule.recurs(3)]), rescue);`,
            `import { Effect } from 'effect'; Effect.retry(work, { times: Infinity, schedule: imported });`,
            `import { Effect } from 'effect'; function f(Infinity: number) { return Effect.retry(work, { times: Infinity }); }`,
            `import { Effect } from 'effect'; Effect.retry(work, { times: Infinity, ...options });`,
            `import { Effect } from 'effect'; Effect.retry(work, { times: Infinity, until: enough });`,
            `import { Effect, Schedule } from 'effect'; Effect.retry(work, Schedule.max([Schedule.recurs(Infinity), Schedule.recurs(2)]));`,
        ],
        invalid: [
            {
                code: `import { Duration, Effect, Schedule, Stream, pipe } from 'effect';\nconst limit = Schedule.spaced(10).pipe(Schedule.upTo({ duration: Duration.infinity }));\nwork.pipe(Effect.retry(limit));\nStream.retry(source, Schedule.recurs(Number.POSITIVE_INFINITY));\nEffect.retry(work, { times: Infinity });\nEffect.retryOrElse(work, Schedule.min([Schedule.recurs(1), Schedule.forever]), recover);\nEffect.retry(work, pipe(Schedule.forever, Schedule.upTo({})));\nEffect.retry(work, Schedule.upTo(Schedule.forever, { duration: 'Infinity' }));`,
                errors: [
                    ['ineffective', 3],
                    ['ineffective', 4],
                    ['ineffective', 5],
                    ['unreachable', 6],
                    ['ineffective', 7],
                    ['ineffective', 8],
                ],
            },
            {
                code: `import { Effect, Schedule } from 'effect';\nconst attempts = [Schedule.recurs(Infinity), Schedule.once] as const;\nEffect.retry(work, Schedule.min(attempts));\nEffect.retry(work, Schedule.concat(Schedule.once, Schedule.recurs(Infinity)));`,
                errors: [
                    ['ineffective', 3],
                    ['ineffective', 4],
                ],
            },
        ],
    },
    'no-joined-path': {
        valid: [
            `import { readFile } from 'node:fs/promises'; import { fileURLToPath } from 'node:url'; readFile(fileURLToPath(import.meta.url)); const key = import.meta.url.slice(7); readFile(import.meta.filename); readFile(input.slice(7));`,

            'const a = `${import.meta.dirname}/**/*.ts`; const b = join(import.meta.dirname, "x"); const c = `https://${host}/x`;',
            `import { readFile } from 'node:fs/promises'; import { fileURLToPath, pathToFileURL } from 'node:url'; const file = pathToFileURL(path); readFile(file); readFile(fileURLToPath(file)); log(file.pathname, file.href);`,
            `const site = new URL('https://example.test'); const link = new URL('./page', import.meta.url); const a = site.origin + site.pathname; const b = link.origin + link.pathname;`,
            `import { writeFile } from 'node:fs/promises'; const file = new URL('file:///tmp/a'); writeFile(file, file.pathname); const a = web.origin + file.pathname;`,
            `const load = (URL, readFile) => { const file = new URL('file:///x'); readFile(file.pathname); return file.origin + file.pathname; };`,
            `import { pathToFileURL } from 'custom'; const file = pathToFileURL(path); const key = file.origin + file.pathname;`,
            `function Folder() { return new.target.dirname + '/module'; }`,
            `import * as fs from 'node:fs'; const file = new URL('file:///tmp/data'); fs.writeFileSync(other, file.pathname); fs.glob(file.pathname, onMatch);`,
            `import { readFile } from 'node:fs/promises'; const load = (url) => readFile(url.pathname);`,
            `const url = new URL('file:///before'); const address = url; address.href = 'https://example.test/page'; const key = url.origin + url.pathname;`,
            `import { readFileSync } from 'node:fs'; const file = new URL('file:///before'); mutate(file); readFileSync(file.pathname);`,
            `import { readFile } from 'node:fs/promises'; const url = new URL('https://example.test/data', 'file:///fallback/'); readFile(url.pathname);`,
            `import { rename } from 'node:fs'; const file = new URL('file:///x'); const move = (rename) => rename(path, file.pathname);`,
            `import { Option } from 'effect'; import { fileURLToPath } from 'node:url'; const path = Option.liftThrowable(fileURLToPath)(entry); Option.map(path, () => { const url = new URL(site); return url.origin + url.pathname; });`,
            `import { Option } from 'effect'; import { fileURLToPath } from 'node:url'; const path = Option.liftThrowable(fileURLToPath)(entry).pipe(Option.orElse(() => Option.some('.'))); Option.map(path, () => { const url = new URL(entry); return url.origin + url.pathname; });`,
            `import { Option } from 'effect'; import { fileURLToPath } from 'node:url'; const resolved = next(); const path = Option.liftThrowable(fileURLToPath)(resolved.url); resolved.url = 'https://example.test/'; Option.map(path, () => { const url = new URL(resolved.url); return url.origin + url.pathname; });`,
            `import { Option } from 'effect'; import { fileURLToPath } from 'node:url'; const path = Option.liftThrowable(fileURLToPath)(entry); Option.map(path, entry => { const url = new URL(entry); return url.origin + url.pathname; });`,
        ],
        invalid: [
            {
                code: `import { readFile } from 'node:fs/promises';\nconst url = import.meta.url; readFile(url.slice(7));\nconst file = url.replace('file://', ''); readFile(file);\nreadFile(new URL(import.meta.url).pathname);\nconst href = new URL('./data', import.meta.url).href; readFile(href.substring(7));`,
                errors: [
                    ['pathname', 2],
                    ['pathname', 3],
                    [
                        'pathname',
                        4,
                        [
                            {
                                messageId: 'pathname',
                                output: `import { readFile } from 'node:fs/promises';\nconst url = import.meta.url; readFile(url.slice(7));\nconst file = url.replace('file://', ''); readFile(file);\nreadFile(new URL(import.meta.url));\nconst href = new URL('./data', import.meta.url).href; readFile(href.substring(7));`,
                            },
                        ],
                    ],
                    ['pathname', 5],
                ],
            },
            {
                code: 'import { pathToFileURL } from "node:url";\nconst file = pathToFileURL(path);\nconst copy = file;\nconst a = `${file.origin}${copy.pathname}`;\nconst b = copy.origin + file["pathname"];',
                errors: [
                    ['origin', 4],
                    ['origin', 5],
                ],
            },
            {
                code: `import { URL } from 'node:url';\nimport { readFile } from 'node:fs/promises';\nimport * as fs from 'node:fs';\nconst file = new URL('file:///a%20b');\nreadFile(file.pathname);\nfs.readFileSync(new URL('./c', import.meta.url).pathname);\nconst label = file.origin + file.pathname;`,
                errors: [
                    [
                        'pathname',
                        5,
                        [
                            {
                                messageId: 'pathname',
                                output: `import { URL } from 'node:url';\nimport { readFile } from 'node:fs/promises';\nimport * as fs from 'node:fs';\nconst file = new URL('file:///a%20b');\nreadFile(file);\nfs.readFileSync(new URL('./c', import.meta.url).pathname);\nconst label = file.origin + file.pathname;`,
                            },
                        ],
                    ],
                    [
                        'pathname',
                        6,
                        [
                            {
                                messageId: 'pathname',
                                output: `import { URL } from 'node:url';\nimport { readFile } from 'node:fs/promises';\nimport * as fs from 'node:fs';\nconst file = new URL('file:///a%20b');\nreadFile(file.pathname);\nfs.readFileSync(new URL('./c', import.meta.url));\nconst label = file.origin + file.pathname;`,
                            },
                        ],
                    ],
                    ['origin', 7],
                ],
            },
            {
                code: `import { pathToFileURL } from 'node:url';\nimport * as fs from 'node:fs';\nconst native = fs;\nconst path = pathToFileURL(source).pathname;\nconst move = native.promises.rename;\nmove(path, new URL('child', 'file:///tmp/').pathname);\nfs.copyFileSync(from, path);\nnative.link(from, path, done);`,
                errors: [
                    ['pathname', 6],
                    [
                        'pathname',
                        6,
                        [
                            {
                                messageId: 'pathname',
                                output: `import { pathToFileURL } from 'node:url';\nimport * as fs from 'node:fs';\nconst native = fs;\nconst path = pathToFileURL(source).pathname;\nconst move = native.promises.rename;\nmove(path, new URL('child', 'file:///tmp/'));\nfs.copyFileSync(from, path);\nnative.link(from, path, done);`,
                            },
                        ],
                    ],
                    ['pathname', 7],
                    ['pathname', 8],
                ],
            },
            {
                code: `import { Option } from 'effect'; import { fileURLToPath } from 'node:url';\nconst resolved = next();\nconst input = Option.liftPredicate(resolved.url, allowed);\nconst path = Option.flatMap(input, Option.liftThrowable(fileURLToPath)).pipe(Option.filter(owned));\nOption.map(path, () => { const url = new URL(resolved.url); return url.origin + url.pathname; });\nOption.map(Option.liftThrowable(fileURLToPath)(resolved.url), () => { const url = new URL(resolved.url); return url.origin + url.pathname; });`,
                errors: [
                    ['origin', 5],
                    ['origin', 6],
                ],
            },
            {
                code: `import { createReadStream, existsSync } from 'node:fs'; import { mkdtempDisposable } from 'node:fs/promises'; import { pathToFileURL } from 'node:url';\ncreateReadStream(new URL('data #1', import.meta.url).pathname);\nmkdtempDisposable(new URL('file:///tmp/session%20').pathname);\nexistsSync(pathToFileURL(name).pathname);`,
                errors: [
                    [
                        'pathname',
                        2,
                        [
                            {
                                messageId: 'pathname',
                                output: `import { createReadStream, existsSync } from 'node:fs'; import { mkdtempDisposable } from 'node:fs/promises'; import { pathToFileURL } from 'node:url';\ncreateReadStream(new URL('data #1', import.meta.url));\nmkdtempDisposable(new URL('file:///tmp/session%20').pathname);\nexistsSync(pathToFileURL(name).pathname);`,
                            },
                        ],
                    ],
                    [
                        'pathname',
                        3,
                        [
                            {
                                messageId: 'pathname',
                                output: `import { createReadStream, existsSync } from 'node:fs'; import { mkdtempDisposable } from 'node:fs/promises'; import { pathToFileURL } from 'node:url';\ncreateReadStream(new URL('data #1', import.meta.url).pathname);\nmkdtempDisposable(new URL('file:///tmp/session%20'));\nexistsSync(pathToFileURL(name).pathname);`,
                            },
                        ],
                    ],
                    [
                        'pathname',
                        4,
                        [
                            {
                                messageId: 'pathname',
                                output: `import { createReadStream, existsSync } from 'node:fs'; import { mkdtempDisposable } from 'node:fs/promises'; import { pathToFileURL } from 'node:url';\ncreateReadStream(new URL('data #1', import.meta.url).pathname);\nmkdtempDisposable(new URL('file:///tmp/session%20').pathname);\nexistsSync(pathToFileURL(name));`,
                            },
                        ],
                    ],
                ],
            },
            {
                code: 'const a = `${import.meta.dirname}/x`;\nconst b = import.meta.dirname + "/x";\nconst root = import.meta.dirname;\nconst c = [root, "x"].join("/");\nconst d = `file://${path}`;',
                errors: [
                    ['path', 1],
                    ['path', 2],
                    ['path', 4],
                    ['url', 5],
                ],
            },
        ],
    },
    'no-nested-run': {
        valid: [
            `import { Effect, ManagedRuntime } from 'effect'; const held = ManagedRuntime.make(layer); register(() => held.runPromise(task), held.dispose); Effect.acquireRelease(Effect.sync(() => ManagedRuntime.make(layer)), r => r.disposeEffect);`,
            `import { Effect } from 'effect'; host.on('x', () => Effect.runFork(run)); Effect.runPromise(Effect.gen(function* () { yield* run; }));`,
            `import { Effect, Stream } from 'effect'; Effect.succeed(() => Effect.runSync(run)); Effect.as(run, { handler: () => Effect.runFork(run) }); Stream.make(() => Effect.runFork(run));`,
            `import { Effect } from 'effect'; Effect.succeed({ run() { return Effect.runFork(task); } });`,
            `import { Effect, Queue, Ref } from 'effect'; Queue.offer(queue, () => Effect.runFork(task)); Ref.make(() => Effect.runFork(task));`,
            `import { Context, Effect } from 'effect'; Effect.sync(() => Effect.runSyncWith(Context.empty()));`,
            `import { Effect } from 'effect'; const read = () => Effect.runSync(task); host.on('read', read);`,
        ],
        invalid: [
            {
                code: `import { ManagedRuntime } from 'effect';\nManagedRuntime.make(layer).context();\nconst services = ManagedRuntime.make(layer).contextEffect;`,
                errors: [
                    ['abandoned', 2],
                    ['abandoned', 3],
                ],
            },
            { code: `import { ManagedRuntime as Runtime } from 'effect'; Runtime.make(services).runPromise(task);`, errors: [['abandoned', 1]] },
            { code: `import { Context, Effect } from 'effect';\nEffect.sync(() => Effect.runSyncWith(Context.empty())(task));`, errors: [['nested', 2]] },
            { code: `import { Effect } from 'effect';\nfunction read() { return Effect.runSync(task); }\nEffect.sync(read);`, errors: [['nested', 2]] },
            { code: `import { Context, Effect } from 'effect';\nconst run = Effect.runSyncWith(Context.empty());\nEffect.sync(() => run(task));`, errors: [['nested', 3]] },
            {
                code: `import { Effect, Stream } from 'effect';\nEffect.map(a, () => Effect.runSync(b));\nEffect.tryPromise({ try: () => Effect.runPromise(b), catch: f });\nStream.map(s, () => Effect.runFork(b));`,
                errors: [
                    ['nested', 2],
                    ['nested', 3],
                    ['nested', 4],
                ],
            },
            {
                code: `import { Effect, SynchronizedRef, TxRef } from 'effect';\nSynchronizedRef.modify(state, () => Effect.runSync(task));\nTxRef.update(state, () => Effect.runSync(compute));`,
                errors: [
                    ['nested', 2],
                    ['nested', 3],
                ],
            },
        ],
    },
    'no-piped-uninterruptible-fork': {
        valid: [
            `import { Effect } from 'effect'; Effect.forkChild(run, { uninterruptible: true }); Effect.uninterruptible(run).pipe(Effect.map(f));`,
            `import { Effect } from 'effect'; Effect.runPromise(Effect.uninterruptible(run)); Effect.runFork(Effect.uninterruptible(run));`,
            `import { Effect } from 'effect'; Effect.forkChild(Effect.uninterruptible(run), { startImmediately: true });`,
            `import { Effect } from 'effect'; Effect.forkIn(scope, { startImmediately: true })(Effect.uninterruptible(run));`,
            `import { Effect } from 'effect'; run.pipe(Effect.uninterruptible, Effect.forkChild(options));`,
            `import { Effect } from 'effect'; const options = { startImmediately: true } as const; run.pipe(Effect.uninterruptible, Effect.forkChild(options));`,
        ],
        invalid: [
            {
                code: `import { Effect } from 'effect';\nEffect.forkChild(Effect.uninterruptible(run));\nrun.pipe(Effect.uninterruptible, Effect.forkDetach);`,
                errors: [
                    ['late', 2, [{ messageId: 'late', output: `import { Effect } from 'effect';\nEffect.forkChild(run, { uninterruptible: true });\nrun.pipe(Effect.uninterruptible, Effect.forkDetach);` }]],
                    ['late', 3, [{ messageId: 'late', output: `import { Effect } from 'effect';\nEffect.forkChild(Effect.uninterruptible(run));\nEffect.forkDetach(run, { uninterruptible: true });` }]],
                ],
            },
            {
                code: `import { Effect } from 'effect';\nEffect.forkIn(scope, { startImmediately: false })(Effect.uninterruptible(run));\nrun.pipe(Effect.uninterruptible, Effect.forkIn(scope));`,
                errors: [
                    ['late', 2],
                    ['late', 3, [{ messageId: 'late', output: `import { Effect } from 'effect';\nEffect.forkIn(scope, { startImmediately: false })(Effect.uninterruptible(run));\nEffect.forkIn(run, scope, { uninterruptible: true });` }]],
                ],
            },
        ],
    },
    'no-promise-in-callback': {
        valid: [
            `import { Effect } from 'effect'; Effect.callback((resume) => { host.once('x', () => resume(Effect.void)); });`,
            `import { Effect } from 'effect'; Effect.callback((resume) => { void pending.then(() => keep(resume)); });`,
            `import { Effect } from 'effect'; Effect.callback((resume) => { void Promise.resolve(1).then(() => { const resume = keep; return resume(2); }); });`,
        ],
        invalid: [
            { code: `import { Effect } from 'effect';\nEffect.callback((resume) => {\nrun().then((n) => resume(Effect.succeed(n))); });`, errors: [['settled', 3]] },
            { code: `import { Effect } from 'effect';\nconst pending = Promise.resolve(Effect.succeed(1));\nEffect.callback<number>((resume) => { void pending.then(resume); });`, errors: [['settled', 3]] },
            { code: `import { Effect } from 'effect';\nconst pending = Promise.resolve(Effect.succeed(1));\nEffect.callback<number>((resume) => { const finish = resume; void pending.then((effect) => finish(effect)); });`, errors: [['settled', 3]] },
        ],
    },
    'no-projection-generator': {
        valid: [
            `import { Effect } from 'effect'; Effect.gen(function* () { const row = yield* open(); return row.count; });`,
            `import { Effect } from 'effect'; const open = makeYieldable(); Effect.gen(function* () { const row = yield* open; return row.count; });`,
            `import { Effect } from 'effect'; const open = Effect.sync(load); Effect.gen(function* () { return yield* open; });`,
            `import { Effect } from 'effect'; const open = Effect.sync(load); Effect.gen(function* () { const row = yield* open; return yield* validate(row); });`,
            `import { Effect } from 'effect'; const open = Effect.sync(load); Effect.gen(function* () { const row = yield* open; return [row, arguments]; });`,
            `import { Effect } from 'effect'; const open = Effect.sync(load); Effect.gen(function* () { const row = yield* open; return () => ({ row, own: this }); });`,
            `import { Effect } from 'effect'; const operation = Effect.gen(function* () { const row = yield* open; return row.count; }); const open = Effect.sync(load);`,
            `import { Effect } from 'effect'; const operation = project(); const open = Effect.sync(load); function project() { return Effect.gen(function* () { const row = yield* open; return row.count; }); }`,
            `import { Effect } from 'effect'; const open = Effect.sync(load); use((Effect) => Effect.gen(function* () { const row = yield* open; return row.count; }));`,
            `import { Effect } from 'effect'; function project(open: Effect.Effect<Row>) { const plan = Effect.gen(function* () { const row = yield* open; return row.count; }); open = replacement; return plan; }`,
            `import { Effect } from 'effect'; function project(plan = Effect.gen(function* () { const row = yield* open; return row.count; }), open: Effect.Effect<Row>) { return plan; }`,
            `import { Effect } from 'effect'; function project(open: Yieldable<Row>) { return Effect.gen(function* () { const row = yield* open; return row.count; }); }`,
        ],
        invalid: [
            { code: `import { Effect } from 'effect';\nconst open = Effect.sync(load);\nEffect.gen(function* () { const row = yield* open; return row.count; });`, output: `import { Effect } from 'effect';\nconst open = Effect.sync(load);\nEffect.map(open, (row) => row.count);`, errors: [['project', 3]] },
            {
                code: `import { gen, sync } from 'effect/Effect';\nconst open = sync(load);\nuse(gen(function* () { const { count } = yield* open; return { count }; }));`,
                output: `import * as Effect from 'effect/Effect';\nimport { sync } from 'effect/Effect';\nconst open = sync(load);\nuse(Effect.map(open, ({ count }) => ({ count })));`,
                errors: [['project', 3]],
            },
            {
                code: `import * as FX from 'effect/Effect';\nfunction project() { const open = FX.sync(load);\nreturn FX.gen(function* () { const row = yield* open; return row; }); }`,
                output: `import * as FX from 'effect/Effect';\nfunction project() { const open = FX.sync(load);\nreturn open; }`,
                errors: [['identity', 3]],
            },
            {
                code: `import { Effect } from 'effect';\nfunction project(open: Effect.Effect<Row>) { return Effect.gen(function* () { const row = yield* open; return row.count; }); }`,
                output: `import { Effect } from 'effect';\nfunction project(open: Effect.Effect<Row>) { return Effect.map(open, (row) => row.count); }`,
                errors: [['project', 2]],
            },
        ],
    },
    'no-run-outside-program': {
        valid: [
            `import { NodeRuntime } from '@effect/platform-node'; NodeRuntime.runMain(program);`,
            `import { NodeRuntime } from '@effect/platform-node'; export const a = 1; if (import.meta.main) { NodeRuntime.runMain(a); }`,
            `import { NodeRuntime } from '@effect/platform-node'; export const describeRunner = () => typeof NodeRuntime.runMain;`,
            `import { NodeRuntime } from '@effect/platform-node'; const launch = NodeRuntime.runMain; if (import.meta.main) launch(program);`,
            `import { NodeRuntime } from '@effect/platform-node'; const launch = NodeRuntime.runMain({ disableErrorReporting: true }); if (import.meta.main) launch(program);`,
        ],
        invalid: [
            { code: `import { NodeRuntime } from '@effect/platform-node';\nexport const start = () => NodeRuntime.runMain(program);`, errors: [['outside', 2]] },
            { code: `import { NodeRuntime } from '@effect/platform-node';\nexport const a = 1;\nNodeRuntime.runMain(a);`, errors: [['outside', 3]] },
            { code: `import { NodeRuntime } from '@effect/platform-node';\nNodeRuntime.runMain(program);\nstart();`, errors: [['outside', 2]] },
            { code: `import { NodeRuntime } from '@effect/platform-node';\nqueueMicrotask(() => NodeRuntime.runMain(program));`, errors: [['outside', 2]] },
            { code: `import { NodeRuntime } from '@effect/platform-node';\nconst launch = NodeRuntime.runMain;\nexport const start = () => launch(program);`, errors: [['outside', 3]] },
            { code: `import { NodeRuntime } from '@effect/platform-node';\nconst launch = NodeRuntime.runMain({ disableErrorReporting: true });\nexport const start = () => launch(program);`, errors: [['outside', 3]] },
        ],
    },
    'no-single-read-cache': {
        valid: [
            `import { Effect } from 'effect'; function* pass() { const load = yield* Effect.cached(work); return { load }; }`,
            `import { Effect } from 'effect'; function* pass() { const load = yield* Effect.cached(work); const first = yield* load; return [first, yield* load]; }`,
            `import { Effect } from 'effect'; function* pass() { const load = yield* Effect.cached(work); for (; yield* load; ) { step(); } }`,
            `import { Effect } from 'effect'; function* pass() { const load = yield* Effect.cached(work); return function* task() { yield* load; }; }`,
            `import { ScopedCache } from 'effect'; function* pass() { const cache = yield* ScopedCache.make(options); return yield* ScopedCache.get(cache, key); }`,
            `import { Effect } from 'effect'; function* pass(Effect) { const load = yield* Effect.cached(work); return yield* load; }`,
        ],
        invalid: [
            {
                code: `import { Cache, Effect } from 'effect';\nfunction* pass() { const load = yield* work.pipe(Effect.cached); return yield* load; }\nconst direct = Effect.flatten(Effect.cached(work));\nfunction* lookup() { const cache = yield* Cache.make(options); return yield* Cache.get(cache, key); }`,
                output: `import { Cache, Effect } from 'effect';\nfunction* pass() { const load = yield* work.pipe(Effect.cached); return yield* load; }\nconst direct = work;\nfunction* lookup() { const cache = yield* Cache.make(options); return yield* Cache.get(cache, key); }`,
                errors: [
                    ['single', 2],
                    ['single', 3],
                    ['single', 4],
                ],
            },
        ],
    },
    'no-untraced-trailing-step': {
        valid: [
            `import { Effect } from 'effect'; Effect.fn('a')(function* () {}, Effect.scoped);`,
            `import { Effect, Stream } from 'effect'; Effect.fn('drain')(function* () { return stream; }, Stream.unwrap, Stream.runDrain);`,
            `import { Effect, Layer } from 'effect'; Effect.fn('launch')(function* () { return layer; }, Layer.unwrap, Layer.launch);`,
            `import { Effect, Stream } from 'effect'; Effect.fn(function* () { return stream; }, Stream.unwrap);`,
        ],
        invalid: [{ code: `import { Effect, Stream } from 'effect';\nEffect.fn('a')(function* () {}, Stream.unwrap);`, errors: [['untraced', 2]] }],
    },
    'require-abort-signal': {
        valid: [
            `import { Effect } from 'effect'; Effect.tryPromise({ try: async (signal) => (await fetch(new Request('https://example.test', { signal }))).json(), catch: wrap });`,
            `import { Effect } from 'effect'; Effect.promise((signal) => fetch('https://example.test', { signal: AbortSignal.any([external, signal]) })).pipe(Effect.timeout('2 seconds'));`,
            `import { Effect } from 'effect'; Effect.promise(() => fetch(request));`,
            `import { Effect } from 'effect'; class URL extends Request {} const call = (url: URL) => Effect.promise(() => fetch(url));`,
            `import { Effect } from 'effect'; Effect.promise(signal => fetch(address, { signal: [signal, external][0] })).pipe(Effect.timeout(100));`,
            `import { Effect } from 'effect'; Effect.promise(() => fetch(request, { signal: external }));`,
            `import { Effect } from 'effect'; Effect.promise((signal) => fetch('https://example.test', configured(signal))).pipe(Effect.timeout('2 seconds'));`,
            `import { Effect } from 'effect'; const make = (fetch) => Effect.promise(() => fetch('https://example.test'));`,
            `import { Effect } from 'effect'; Effect.promise(() => deferredContainer.fetch('https://example.test'));`,
            `import { Effect } from 'effect'; Effect.promise(() => watchSdk()).pipe(Effect.timeout('2 seconds'));`,
            `import { Effect } from 'effect'; Effect.promise((signal) => fetch(new Request('https://example.test', { signal }), { signal: undefined })).pipe(Effect.timeout(100));`,
            `import { Effect } from 'effect'; import { promises } from 'node:fs'; function raw(signal: AbortSignal) { return promises.readFile(path, { signal }); } Effect.promise(raw);`,
            `import { Effect } from 'effect'; Effect.promise((signal) => { observe(signal); const requestSignal = signal; return fetch('https://example.test', { signal: requestSignal }); }).pipe(Effect.timeout(100));`,
        ],
        invalid: [
            {
                code: `import { Effect } from 'effect'; import { URL } from 'node:url';\nEffect.promise(() => fetch(new URL(endpoint)));\nEffect.promise(() => fetch(URL.parse(endpoint)!));\nconst request = (url: URL) => Effect.promise(() => fetch(url));\nEffect.promise(signal => fetch(endpoint, { signal: [signal, external][1] })).pipe(Effect.timeout(100));`,
                errors: [
                    [
                        'dropped',
                        2,
                        [
                            {
                                messageId: 'dropped',
                                output: `import { Effect } from 'effect'; import { URL } from 'node:url';\nEffect.promise((signal) => fetch(new URL(endpoint), { signal }));\nEffect.promise(() => fetch(URL.parse(endpoint)!));\nconst request = (url: URL) => Effect.promise(() => fetch(url));\nEffect.promise(signal => fetch(endpoint, { signal: [signal, external][1] })).pipe(Effect.timeout(100));`,
                            },
                        ],
                    ],
                    [
                        'dropped',
                        3,
                        [
                            {
                                messageId: 'dropped',
                                output: `import { Effect } from 'effect'; import { URL } from 'node:url';\nEffect.promise(() => fetch(new URL(endpoint)));\nEffect.promise((signal) => fetch(URL.parse(endpoint)!, { signal }));\nconst request = (url: URL) => Effect.promise(() => fetch(url));\nEffect.promise(signal => fetch(endpoint, { signal: [signal, external][1] })).pipe(Effect.timeout(100));`,
                            },
                        ],
                    ],
                    [
                        'dropped',
                        4,
                        [
                            {
                                messageId: 'dropped',
                                output: `import { Effect } from 'effect'; import { URL } from 'node:url';\nEffect.promise(() => fetch(new URL(endpoint)));\nEffect.promise(() => fetch(URL.parse(endpoint)!));\nconst request = (url: URL) => Effect.promise((signal) => fetch(url, { signal }));\nEffect.promise(signal => fetch(endpoint, { signal: [signal, external][1] })).pipe(Effect.timeout(100));`,
                            },
                        ],
                    ],
                    ['timeout', 5],
                ],
            },
            {
                code: `import { Effect, pipe } from 'effect';\nEffect.tryPromise(() => globalThis.fetch('https://example.test'));\nEffect.timeout(Effect.promise((signal) => { observe(signal); return fetch('https://example.test'); }), '2 seconds');\npipe(Effect.promise(() => fetch('https://example.test', { signal: external })), Effect.map(convert), Effect.timeoutOption('2 seconds'));\nEffect.promise((signal = external) => fetch('https://example.test', { signal }));`,
                errors: [
                    [
                        'dropped',
                        2,
                        [
                            {
                                messageId: 'dropped',
                                output: `import { Effect, pipe } from 'effect';\nEffect.tryPromise((signal) => globalThis.fetch('https://example.test', { signal }));\nEffect.timeout(Effect.promise((signal) => { observe(signal); return fetch('https://example.test'); }), '2 seconds');\npipe(Effect.promise(() => fetch('https://example.test', { signal: external })), Effect.map(convert), Effect.timeoutOption('2 seconds'));\nEffect.promise((signal = external) => fetch('https://example.test', { signal }));`,
                            },
                        ],
                    ],
                    [
                        'timeout',
                        3,
                        [
                            {
                                messageId: 'timeout',
                                output: `import { Effect, pipe } from 'effect';\nEffect.tryPromise(() => globalThis.fetch('https://example.test'));\nEffect.timeout(Effect.promise((signal) => { observe(signal); return fetch('https://example.test', { signal }); }), '2 seconds');\npipe(Effect.promise(() => fetch('https://example.test', { signal: external })), Effect.map(convert), Effect.timeoutOption('2 seconds'));\nEffect.promise((signal = external) => fetch('https://example.test', { signal }));`,
                            },
                        ],
                    ],
                    ['timeout', 4],
                    ['defaulted', 5],
                ],
            },
            {
                code: `import { Effect } from 'effect';\nimport * as fs from 'node:fs/promises';\nimport { setTimeout as wait } from 'node:timers/promises';\nEffect.promise(() => fs.readFile(path, 'utf-8'));\nEffect.timeoutOption('2 seconds')(Effect.promise(() => wait(50)));\nconst load = (url: string) => Effect.promise(() => fetch(url));`,
                errors: [
                    ['dropped', 4],
                    ['timeout', 5],
                    [
                        'dropped',
                        6,
                        [
                            {
                                messageId: 'dropped',
                                output: `import { Effect } from 'effect';\nimport * as fs from 'node:fs/promises';\nimport { setTimeout as wait } from 'node:timers/promises';\nEffect.promise(() => fs.readFile(path, 'utf-8'));\nEffect.timeoutOption('2 seconds')(Effect.promise(() => wait(50)));\nconst load = (url: string) => Effect.promise((signal) => fetch(url, { signal }));`,
                            },
                        ],
                    ],
                ],
            },
            {
                code: `import { Effect } from 'effect';\nEffect.promise((signal) => fetch('https://example.test', { ...{ signal }, ...known, signal: undefined }));\nEffect.promise(() => fetch(new Request('https://example.test')));\nEffect.promise((...signals) => fetch('https://example.test', { signal: signals[0] }));`,
                errors: [
                    ['dropped', 2],
                    [
                        'dropped',
                        3,
                        [
                            {
                                messageId: 'dropped',
                                output: `import { Effect } from 'effect';\nEffect.promise((signal) => fetch('https://example.test', { ...{ signal }, ...known, signal: undefined }));\nEffect.promise((signal) => fetch(new Request('https://example.test'), { signal }));\nEffect.promise((...signals) => fetch('https://example.test', { signal: signals[0] }));`,
                            },
                        ],
                    ],
                    ['defaulted', 4],
                ],
            },
            {
                code: `import { Effect } from 'effect';\nEffect.promise((signal) => fetch(new Request('https://example.test', { signal }), { signal: null }));\nEffect.promise((signal) => { observe(signal); return fetch('https://example.test', { signal: AbortSignal.timeout(5_000) }); }).pipe(Effect.timeout(100));\nEffect.promise((signal = fallback) => { const current = signal; const owner = current; return fetch('https://example.test', { signal: owner }); });\nconst short = Effect.timeout(10);\nshort(Effect.promise(() => fetch('https://example.test')));`,
                errors: [
                    ['dropped', 2],
                    ['timeout', 3],
                    ['defaulted', 4],
                    [
                        'timeout',
                        6,
                        [
                            {
                                messageId: 'timeout',
                                output: `import { Effect } from 'effect';\nEffect.promise((signal) => fetch(new Request('https://example.test', { signal }), { signal: null }));\nEffect.promise((signal) => { observe(signal); return fetch('https://example.test', { signal: AbortSignal.timeout(5_000) }); }).pipe(Effect.timeout(100));\nEffect.promise((signal = fallback) => { const current = signal; const owner = current; return fetch('https://example.test', { signal: owner }); });\nconst short = Effect.timeout(10);\nshort(Effect.promise((signal) => fetch('https://example.test', { signal })));`,
                            },
                        ],
                    ],
                ],
            },
            {
                code: `import { Effect } from 'effect';\nimport { promises } from 'node:fs';\nimport { scheduler } from 'node:timers/promises';\nfunction raw() { return promises.readFile(path); }\nEffect.tryPromise({ try: raw, catch: wrap });\nEffect.promise(() => scheduler.wait(50));\nEffect.raceFirst(Effect.succeed('stop'), Effect.promise(() => fetch('https://example.test', { signal: external })));`,
                errors: [
                    ['dropped', 4],
                    [
                        'dropped',
                        6,
                        [
                            {
                                messageId: 'dropped',
                                output: `import { Effect } from 'effect';\nimport { promises } from 'node:fs';\nimport { scheduler } from 'node:timers/promises';\nfunction raw() { return promises.readFile(path); }\nEffect.tryPromise({ try: raw, catch: wrap });\nEffect.promise((signal) => scheduler.wait(50, { signal }));\nEffect.raceFirst(Effect.succeed('stop'), Effect.promise(() => fetch('https://example.test', { signal: external })));`,
                            },
                        ],
                    ],
                    ['timeout', 7],
                ],
            },
            { code: `import { Effect } from 'effect';\nEffect.promise((signal) => { observe(signal); return fetch('https://example.test', { signal: new AbortController().signal }); }).pipe(Effect.timeout(100));`, errors: [['timeout', 2]] },
            { code: `import { Effect } from 'effect';\nEffect.promise((signal) => fetch('https://example.test', { signal: (observe(signal), external) })).pipe(Effect.timeout(100));`, errors: [['timeout', 2]] },
        ],
    },
    'error-class-name': {
        valid: [
            `import { Schema } from 'effect'; class ReadError extends Schema.TaggedError<ReadError>()('ReadError', {}) {}`,
            `import { Schema } from 'other'; class Missing extends Schema.TaggedError<Missing>()('Missing', {}) {}`,
            `import { Schema } from 'effect'; class Missing extends choose(Schema.TaggedError) {}`,
        ],
        invalid: [
            { code: `import { Schema } from 'effect';\nclass Missing extends Schema.TaggedError<Missing>()('Missing', {}) {}`, errors: [['suffix', 2, [{ messageId: 'suffix', output: `import { Schema } from 'effect';\nclass MissingError extends Schema.TaggedError<MissingError>()('Missing', {}) {}` }]]] },
            {
                code: `import * as Runtime from 'effect';\nconst Base = Runtime.Schema.TaggedError<Missing>()('Missing', {});\nclass Missing extends Base {}`,
                errors: [['suffix', 3, [{ messageId: 'suffix', output: `import * as Runtime from 'effect';\nconst Base = Runtime.Schema.TaggedError<MissingError>()('Missing', {});\nclass MissingError extends Base {}` }]]],
            },
        ],
    },
    'no-catch-all-before-union-member': {
        valid: [
            `import { Schema } from 'effect'; Schema.Union([Schema.String, Schema.Unknown]);`,
            `import { Schema } from 'effect'; Schema.Union([Schema.Unknown, Schema.String], { mode: 'oneOf' });`,
            `import { Schema } from 'effect'; const options = { mode: 'oneOf' } as const; Schema.Union([Schema.Void, Schema.String], options);`,
            `import { Schema } from 'effect'; const make = (options) => Schema.Union([Schema.Unknown, Schema.String], options);`,
            `import { Schema } from 'other'; Schema.Union([Schema.Unknown, Schema.String]);`,
            `import { Schema } from 'effect'; Schema.Union([Schema.Unknown, Schema.Never]);`,
            `import { Schema } from 'effect'; Schema.Union([Schema.Unknown, ...rest]);`,
            `import { Schema } from 'effect'; Schema.Union([...[Schema.String], Schema.Unknown]);`,
        ],
        invalid: [
            { code: `import { Schema } from 'effect';\nSchema.Union([Schema.Unknown, Schema.String]);`, errors: [['shadowed', 2, [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nSchema.Union([Schema.String, Schema.Unknown]);` }]]] },
            {
                code: `import { Schema } from 'effect';\nconst members = [Schema.Void, Schema.DateTimeUtcFromString] as const;\nSchema.Union(members, { mode: 'anyOf' });`,
                errors: [['shadowed', 2, [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nconst members = [Schema.DateTimeUtcFromString, Schema.Void] as const;\nSchema.Union(members, { mode: 'anyOf' });` }]]],
            },
            {
                code: `import { Schema } from 'effect';\nconst Fallback = Schema.Unknown;\nSchema.Union([Fallback, Schema.Array(Schema.String)]);`,
                errors: [['shadowed', 3, [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nconst Fallback = Schema.Unknown;\nSchema.Union([Schema.Array(Schema.String), Fallback]);` }]]],
            },
            { code: `import { Schema } from 'effect';\nSchema.Union([...[Schema.Unknown], Schema.DateTimeUtcFromString]);`, errors: [['shadowed', 2, [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nSchema.Union([...[Schema.DateTimeUtcFromString], Schema.Unknown]);` }]]] },
            { code: `import { Schema } from 'effect';\nSchema.Union([Schema.Unknown, ...[Schema.String]]);`, errors: [['shadowed', 2, [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nSchema.Union([Schema.String, ...[Schema.Unknown]]);` }]]] },
        ],
    },
    'no-duplicate-body': {
        valid: [
            `const left = (x, y) => x - y; const right = (a, b) => b - a;`,
            `const left = (x) => trim(x).name; const right = (s) => trim(s).title;`,
            `const left = (x) => x + start; const right = (start) => start + offset;`,
            `const left = (n) => ({ n, cost: n * 2 }); const right = (m) => ({ m, cost: m * 2 });`,
            `const left = ({ n }) => n * 2; const right = ({ m }) => m * 2;`,
            `const left = ({ n = 1 }) => n * 2; const right = ({ m = 1 }) => m * 2;`,
            `const left = (x = 1) => x + 1; const right = (y = 2) => y + 1;`,
            `const left = (x: string) => x.slice(2); const right = (y: string[]) => y.slice(2);`,
            `const left = async x => read(x); const right = x => read(x);`,
            `function first(x) { if (x) return\nvalue(x); } function second(y) { if (y) return value(y); }`,
            `const left = x => x.map(y => x.indexOf(y)); const right = xs => xs.map(x => xs.indexOf(xs));`,
            `const first = data.map(v => Math.abs(v)); const second = more.map(x => Math.abs(x));`,
            `class A { private load(s) { return this.parse(s); } } class B { private load(s) { return this.parse(s); } }`,
            `class A { open() { return this.read(1); } start() { return this.read(1); } }`,
            `class A { private left(x: string): string; private left(x: unknown) { return String(x).trim(); } private right(x: number): string; private right(x: unknown) { return String(x).trim(); } }`,
            `function left(n) { return eval('n + 1'); } function right(k) { return eval('n + 1'); }`,
            `function left() { const fname = () => 1; return fname.name; } function right() { const other = () => 1; return other.name; }`,
            `function first(s: string): string; function first(s: unknown) { return String(s).trim(); } function second(s: number): string; function second(s: unknown) { return String(s).trim(); }`,
            `const left = () => []; const right = () => [];`,
        ],
        invalid: [
            { code: `const scale = (n: number) => n * 2;\nfunction double(value: number) { return value * 2; }`, errors: [['duplicate', 2]] },
            { code: `function trim(raw) { const s = raw.trim(); return s.slice(1); }\nfunction clean(text) { const t = text.trim(); return t.slice(1); }`, errors: [['duplicate', 2]] },
            { code: `const project = rows => rows.map(row => row.cost * 2);\nconst total = items => items.map(item => item.cost * 2);`, errors: [['duplicate', 2]] },
            { code: `const left = ({ value: n = 1 }) => ({ cost: n * 2 });\nconst right = ({ value: m = 1 }) => ({ cost: m * 2 });`, errors: [['duplicate', 2]] },
            { code: `const left = async n => await read(n);\nconst right = async m => await read(m);`, errors: [['duplicate', 2]] },
            { code: `class A { #lower(s) { return s.trim().toLowerCase(); }\nprivate normalize(text) { return text.trim().toLowerCase(); } }`, errors: [['duplicate', 2]] },
            {
                code: `const a = n => n + 1;\nconst b = n => n + 1;\nconst c = x => x + 1;`,
                errors: [
                    ['duplicate', 2],
                    ['duplicate', 3],
                ],
            },
        ],
    },
    'no-function-scoped-constant': {
        valid: [
            `import { Schema } from 'effect'; const of = <A>(item: A) => Schema.Struct({ item }); const Tree = Schema.Struct({ next: Schema.suspend(() => Schema.Array(Tree)) }); const Derived = Tree.mapFields((fields) => ({ ...fields, at: Schema.Array(Schema.String) }));`,
            `import { Schema } from 'effect'; export const placed = <F extends Schema.Struct.Fields>(fields: F) => Schema.Struct({ ...fields, asset: Schema.String }).pipe(Schema.encodeKeys({ asset: 'assetId' }));`,
            `import { pipe, Schema } from 'effect'; export const wire = (cause: typeof Schema.String) => pipe(Schema.Unknown, Schema.decodeTo(Schema.Struct({ cause })), Schema.decodeTo(Schema.Unknown));`,
            `import { Schema } from 'effect'; export const encode = (schema: typeof Schema.Int) => Schema.encodeTo(Schema.Number)(schema);`,
            `const pattern = 'x'; export const read = (text) => new RegExp(pattern, 'g').test(text);`,
            `const pattern = 'x'; export const read = (text) => new RegExp(pattern, 'y').exec(text);`,
            `export const scan = (text) => /x/yu.exec(text);`,
            `export const read = (text) => /x/u.test(text);`,
            `export const read = (text) => RegExp('x', 'u').test(text);`,
            `export const scan = (text, flags) => RegExp('x', flags).exec(text);`,
            `const flags = 'u'; export const make = () => new RegExp('x', flags);`,
            `const source = 'x'; export const read = (text, RegExp) => RegExp(source).test(text);`,
            `export const adjust = (text) => { const pattern = /x/u; tune(pattern); return pattern.test(text); };`,
            `import { Effect, Layer } from 'effect'; const source = 'x'; export const live = Layer.effect(Service, Effect.gen(function* () { const pattern = new RegExp(source); return (text) => pattern.test(text); }));`,
        ],
        invalid: [
            { code: `import { Schema } from 'effect';\nconst read = (raw) => {\nconst Row = Schema.Struct({ rows: Schema.Array(Schema.String) });\nreturn Row; };`, errors: [['rebuilt', 3]] },
            {
                code: `import { pipe, Schema } from 'effect';\nconst Row = Schema.Struct({ asset: Schema.String });\nexport const encode = (later) => pipe(Row, Schema.encodeKeys({ asset: 'assetId' }), later);`,
                errors: [['rebuilt', 3]],
            },
            { code: `import { pipe, Schema } from 'effect';\nexport const read = (raw) => pipe(raw, Schema.decodeUnknownSync(Schema.String));`, errors: [['rebuilt', 2]] },
            { code: `import { Schema } from 'effect';\nexport const encode = () => Schema.encodeTo(Schema.Number)(Schema.Int);`, errors: [['rebuilt', 2]] },
            { code: `const flags = 'iu'; export const read = (text) => globalThis.RegExp('x', flags).test(text);`, errors: [['rebuilt', 1]] },
            { code: `const source = 'x'; export const read = (text) => { const pattern = new RegExp(source, 'u'); return pattern.exec(text); };`, errors: [['rebuilt', 1]] },
        ],
    },
    'no-redundant-schema-type': {
        valid: [
            `import { Schema } from 'effect'; class Row extends Schema.Opaque<Row>()(Schema.Struct({})) {} const read = (row: Row) => row;`,
            `import { Schema } from 'effect'; const Port = Schema.Int.pipe(Schema.brand('Port')); type Port = typeof Port.Type;`,
            `import { Schema } from 'effect'; export class Owner { static readonly Names = Schema.Struct({ key: Schema.String }); static read(names: typeof Owner.Names.Type) { return names.key; } }`,
            `import { Schema } from 'effect'; const Row = Schema.Struct({}); const read = (row: typeof Row.Type) => row;`,
            `import { Schema } from 'effect'; class Row extends Schema.Opaque<Row, { readonly row: unique symbol }>()(Schema.Struct({})) {} export class Owner { static readonly Row = Row; }`,
            `import { Schema } from 'effect'; class Row extends Schema.Opaque<Row>()(Schema.Struct({})) { static empty() { return Row.make({}); } } export class Owner { static readonly Row = Row; }`,
            `import { Schema } from 'effect'; class Row extends Schema.Opaque<Row>()(Schema.Struct({})) {} const rows = Schema.Array(Row); export class Owner { static readonly Row = Row; }`,
            `import { Context, Schema } from 'effect'; class Row extends Schema.Opaque<Row>()(Schema.Struct({})) {} export class Store extends Context.Service<Store>()('Store', { make: (row: Row) => load(row) }) { static readonly Row = Row; }`,
            `import { Schema } from 'other'; class Row extends Schema.Opaque<Row>()(Schema.Struct({})) {} export class Owner { static readonly Row = Row; }`,
            `import { Schema } from 'effect'; export const Row = Schema.Struct({}); export type Row = typeof Row.Type;`,
            `import { Schema } from 'effect'; const Spec = Schema.Struct({}); type Row = typeof Spec.Type; const copy = (row: Row): Row => row;`,
            `import { Schema } from 'effect'; class Row extends Schema.Opaque<number>()(Schema.Struct({})) {} export class Owner { static readonly Row = Row; }`,
            `import { Schema } from 'effect'; class Owner extends Schema.Opaque<Owner>()(Schema.Struct({})) { static readonly Names = Schema.Struct({}); } type Name = typeof Owner.Names.Type; export type { Name };`,
            `import { Schema } from 'effect'; const Row = Schema.Struct({}); type Input = typeof Row.Type; const read = (Row: string, row: Input) => row;`,
            `import { Schema } from 'effect'; const Row = Schema.Struct({ key: Schema.String }); type Input = typeof Row.Type; export interface Nested extends Input { readonly extra: string }`,
            `import { Schema } from 'effect'; class Row extends Schema.Opaque<Row>()(Schema.Struct({ key: defaultField(this) })) {} export class Owner { static readonly Row = Row; }`,
            `import { Schema } from 'effect'; class Row extends Schema.Opaque<Row>()(Schema.Struct({ key: read() })) {} initialize(); export class Owner { static readonly Row = Row; }`,
        ],
        invalid: [
            {
                code: `import { Schema } from 'effect';\nconst Row = Schema.Struct({}).annotate({});\ntype Row = typeof Row.Type;`,
                errors: [['paired', 3]],
            },
            {
                code: `import { Schema } from 'effect';\nclass Names extends Schema.Opaque<Names>()(Schema.Struct({ key: Schema.String })) {}\nexport class Owner { static readonly Names = Names; static read(names: Names) { return names.key; } }`,
                errors: [['forwarded', 3]],
            },
            {
                code: `import { Schema } from 'effect';\nclass Owner { static readonly Row = Schema.Struct({}); }\ntype Input = typeof Owner.Row.Type;\nconst read = (row: Input) => row;`,
                output: `import { Schema } from 'effect';\nclass Owner { static readonly Row = Schema.Struct({}); }\nconst read = (row: typeof Owner.Row.Type) => row;`,
                errors: [['paired', 3]],
            },
            {
                code: `import { Schema } from 'effect';\nconst Model = Schema.Struct({}).annotate({});\ntype Input = typeof Model.Type;\nconst read = (row: Input) => row;`,
                output: `import { Schema } from 'effect';\nconst Model = Schema.Struct({}).annotate({});\nconst read = (row: typeof Model.Type) => row;`,
                errors: [['paired', 3]],
            },
            {
                code: `import { Schema } from 'effect';\nconst Modes = Schema.Literals(['left', 'right']);\ntype Modes = (typeof Modes)['Type'];\nconst left = Modes.make('left');\nconst right = Modes.make('right');\nexport const read = (mode: Modes) => mode === left ? right : left;`,
                output: `import { Schema } from 'effect';\nconst Modes = Schema.Literals(['left', 'right']);\nconst left = Modes.make('left');\nconst right = Modes.make('right');\nexport const read = (mode: typeof Modes.Type) => mode === left ? right : left;`,
                errors: [['paired', 3]],
            },
            {
                code: `import { Schema } from 'effect';\nconst Row = Schema.TaggedUnion({ Data: { id: Schema.String } });\ntype Event = typeof Row.cases.Data.Type;\nexport const read = (row: Event) => row.id;`,
                output: `import { Schema } from 'effect';\nconst Row = Schema.TaggedUnion({ Data: { id: Schema.String } });\nexport const read = (row: typeof Row.cases.Data.Type) => row.id;`,
                errors: [['paired', 3]],
            },
        ],
    },
    'no-chained-assertion': {
        valid: [`const point = [1, 2] as const;`, `const args = ({ a: 1 } as const) satisfies Input;`, `const read = value as Input;`],
        invalid: [
            { code: `const row = value as unknown as Row;`, errors: [['chain', 1]] },
            { code: `const row = <Row><unknown>value;`, errors: [['chain', 1]] },
            { code: `const row = (<unknown>value) as object as Row;`, errors: [['chain', 1]] },
        ],
    },
    'no-erased-literal': {
        valid: [`const payload: unknown = parse(raw);`, `const payload = { id: 42 } satisfies object;`, `let value: unknown = null;`],
        invalid: [
            { code: `const payload: unknown = { id: 42 };`, output: `const payload = { id: 42 };`, errors: [['erased', 1]] },
            { code: `const payload: object = [1, 2];`, output: `const payload = [1, 2];`, errors: [['erased', 1]] },
        ],
    },
    'no-asserted-row-type': {
        valid: [
            `import type { SqlClient } from 'effect/sql'; const select = (sql: SqlClient.SqlClient) => sql.unsafe('select 1');`,
            `import type { SqlClient } from 'other'; const select = (sql: SqlClient.SqlClient) => sql.unsafe<{ a: number }>('select 1');`,
            `import { Effect } from 'effect'; Effect.unsafe<{ a: number }>('select 1');`,
            `import type { SqlClient } from 'effect/sql'; const select = (sql: SqlClient.SqlClient) => ((sql) => sql.unsafe<{ a: number }>('select 1'))(other);`,
            `import { SqlClient } from 'effect/sql'; SqlClient.SqlClient.use((service) => other.unsafe<{ a: number }>('select 1'));`,
            `import type { SqlClient } from 'effect/sql'; const select = (sql: SqlClient.SqlClient) => sql.unsafe<object>('select 1');`,
            `import type { SqlClient, SqlConnection } from 'effect/sql'; const select = (sql: SqlClient.SqlClient) => sql.unsafe<SqlConnection.Row>('select 1');`,
            `import type { SqlClient } from 'effect/sql'; const select = (sql: SqlClient.SqlClient) => sql.unsafe<{ readonly [column: string]: unknown }>('select 1');`,
            `import { SqlClient } from 'effect/sql'; SqlClient.SqlClient.use((service) => { service = substitute; return service.unsafe<{ a: number }>('select 1'); });`,
            `import { Statement } from 'other'; Statement.statement<{ a: number }>(acquire, compiler, strings, params, attributes, undefined);`,
            `import type { SqlClient } from 'effect/sql'; const select = (sql: SqlClient.Base | Other) => sql.unsafe<{ a: number }>('select 1');`,
        ],
        invalid: [
            { code: `import type { SqlClient } from 'effect/sql';\nconst select = (sql: SqlClient.SqlClient) => sql.unsafe<{ a: number }>('select 1');`, errors: [['asserted', 2]] },
            { code: `import { SqlClient } from 'effect/sql';\nSqlClient.SqlClient.use((service) => service.unsafe<{ a: number }>('select 1'));`, errors: [['asserted', 2]] },
            { code: `import { Effect } from 'effect'; import { SqlClient as Db } from 'effect/sql';\nEffect.gen(function* () { const client = yield* Db.SqlClient; const current = client; return current.unsafe<{ a: number }>('select 1'); });`, errors: [['asserted', 2]] },
            { code: `import type * as Sql from 'effect/sql';\nconst select = (sql: Sql.SqlClient.Base) => sql<{ a: number }>\`select 1\`;`, errors: [['asserted', 2]] },
            { code: `import { Context } from 'effect'; import { SqlClient } from 'effect/sql';\nContext.get(context, SqlClient.SqlClient).unsafe<{ a: number }>('select 1');`, errors: [['asserted', 2]] },
            { code: `import type { SqlClient } from 'effect/sql';\nconst sql: SqlClient.SqlClient = make();\nsql.unsafe<{ a: number }>('select 1');`, errors: [['asserted', 3]] },
            { code: `import type { SqlClient } from 'effect/sql';\nconst select = (sql: SqlClient.Base & Config, strings: TemplateStringsArray) => sql<{ a: number }>(strings);`, errors: [['asserted', 2]] },
            { code: `import { Statement } from 'effect/sql';\nStatement.statement<{ a: number }>(acquire, compiler, strings, params, attributes, undefined);`, errors: [['asserted', 2]] },
            { code: `import { SqlClient } from 'effect/sql';\nSqlClient.SqlClient.useSync((sql) => sql.safe.withoutTransforms().unsafe<{ a: number }>('select 1'));`, errors: [['asserted', 2]] },
            { code: `import { Effect } from 'effect'; import { SqlClient } from 'effect/sql';\nEffect.gen(function* () { const [other, sql] = yield* Effect.all([Other, SqlClient.SqlClient]); return sql.unsafe<{ a: number }>('select 1'); });`, errors: [['asserted', 2]] },
            { code: `import type { SqliteClient } from '@effect/sql-sqlite-node';\nconst select = (sql: SqliteClient.SqliteClient) => sql.unsafe<{ a: number }>('select 1');`, errors: [['asserted', 2]] },
            { code: `import type { SqliteClient } from '@effect/sql-sqlite-node/SqliteClient';\nconst select = (sql: SqliteClient) => sql.unsafe<{ a: number }>('select 1');`, errors: [['asserted', 2]] },
            { code: `import { Effect } from 'effect'; import { SqlClient } from 'effect/sql';\nEffect.gen(function* () { const { database: sql } = yield* Effect.all({ database: SqlClient.SqlClient }); return sql.unsafe<{ a: number }>('select 1'); });`, errors: [['asserted', 2]] },
        ],
    },
    'no-readonly-wrapper': {
        valid: [
            `type A = Readonly<Record<string, number>>;`,
            `type Readonly<T> = { value: T }; type A = Readonly<{ a: string }>;`,
            `import type { Readonly } from 'other'; type A = Readonly<{ a: string }>;`,
            `const read = <Readonly>() => { type A = Readonly<{ a: string }>; };`,
            `type A = Readonly<{ consume(value: string): void }>;`,
            `type A = Readonly<{ (): string; a: string }>; type B = Readonly<{ new (): string }>;`,
            `type A = Readonly<{ get value(): string }>;`,
            `type A<T> = Readonly<T[] | number[]>;`,
        ],
        invalid: [
            { code: `type A = Readonly<{ a: string; readonly b: number }>;`, errors: [['wrapped', 1]], output: `type A = { readonly a: string; readonly b: number };` },
            { code: `type A = Readonly<{ [key: string]: string; flag?: string }>;`, errors: [['wrapped', 1]], output: `type A = { readonly [key: string]: string; readonly flag?: string };` },
            { code: `type A = Readonly</* Derived */ { a: string }>;`, errors: [['wrapped', 1]] },
            { code: `type Words = Readonly<string[]>;`, errors: [['sequence', 1]], output: `type Words = readonly string[];` },
            { code: `type Word = Readonly<[first: string, ...rest: string[]]>[];`, errors: [['sequence', 1]], output: `type Word = (readonly [first: string, ...rest: string[]])[];` },
            { code: `type Word = Readonly<string[]>[number];`, errors: [['sequence', 1]], output: `type Word = (readonly string[])[number];` },
            { code: `type Word = Readonly</* Retained */ string[]>;`, errors: [['sequence', 1]] },
            { code: `type Word = Readonly<readonly [string, number]>[];`, errors: [['sequence', 1]], output: `type Word = (readonly [string, number])[];` },
        ],
    },
    'no-unchecked-type-predicate': {
        valid: [
            `const is = <K extends keyof Table>(key: K, value: unknown): value is Table[K] => test(key, value);`,
            `const is = <A>(values: readonly A[], value: unknown): value is A => values.some((item) => Object.is(item, value));`,
            `function is<A>(this: { test: (input: unknown) => input is A }, input: unknown): input is A { return this.test(input); }`,
            `const is = <A extends never>(value: unknown): value is A => false;`,
            `declare function is<A>(value: unknown): value is A;`,
            `const is = <A, Items extends readonly A[]>(items: Items, value: unknown): value is A => items.some((item) => Object.is(item, value));`,
            `const is = <A>(input: A | undefined): input is A => input !== undefined;`,
            `const is = <A>(value: unknown, check: (input: unknown) => input is A): value is A => check(value);`,
            `function is<A>(value: unknown, check: (input: unknown) => asserts input is A): value is A { check(value); return true; }`,
        ],
        invalid: [
            { code: `const is = <A>(value: unknown): value is A => value !== null;`, errors: [['unchecked', 1]] },
            { code: `const is = <A extends { name: string }>(value: unknown): value is A => value !== null;`, errors: [['unchecked', 1]] },
            { code: `function check<A extends string>(value: unknown): asserts value is A { if (typeof value !== 'string') throw new Error(); }`, errors: [['unchecked', 1]] },
            { code: `const is = <A>(value: unknown, witness: readonly A[]): value is A => typeof value === 'string';`, errors: [['unchecked', 1]] },
            { code: `function is<A>(value: unknown, witness: readonly A[]): value is A { type Witness = typeof witness; return typeof value === 'string'; }`, errors: [['unchecked', 1]] },
            { code: `const is = <A>(value: unknown | A): value is A => typeof value === 'string';`, errors: [['unchecked', 1]] },
            { code: `const is = <A>(value: unknown, items: readonly A[]): value is A => items.length > 0 && typeof value === 'string';`, errors: [['unchecked', 1]] },
            { code: `const is = <A>(value: unknown, items: ReadonlyArray<A>): value is A => items.length > 0;`, errors: [['unchecked', 1]] },
            { code: `const is = <A>(value: unknown, check: (input: unknown) => input is A): value is A => { check(value); return true; };`, errors: [['unchecked', 1]] },
            { code: `const is = <A>(value: unknown, items: readonly A[]): value is A => (void items, typeof value === 'string');`, errors: [['unchecked', 1]] },
            { code: `function is<A>(this: { test: (input: unknown) => input is A }, input: unknown): input is A { return typeof input === 'string'; }`, errors: [['unchecked', 1]] },
        ],
    },
    'no-eval-worker': {
        valid: [
            `new Worker(new URL('./worker.ts', import.meta.url), { name: 'x' });`,
            `const open = (Worker, source) => new Worker(source, { eval: true });`,
            `const open = (URL, blob) => new SharedWorker(URL.createObjectURL(blob));`,
            `import { Worker } from 'node:worker_threads'; new Worker(path, { eval: true, ...options, eval: false });`,
            `const bundle = await response.blob(); new Worker(URL.createObjectURL(bundle));`,
            `const bundle = new Blob([await response.arrayBuffer()]); new Worker(URL.createObjectURL(bundle));`,
            `import { Worker } from 'node:worker_threads'; new Worker(new URL('./worker.mts', import.meta.url), { eval: 0 });`,
            `import { Worker } from 'node:worker_threads'; new Worker(path, { eval: !true });`,
            `const prefix = './workers/'; new Worker(prefix + moduleName);`,
        ],
        invalid: [
            { code: `import { Worker as Thread } from 'node:worker_threads'; new Thread(source, { eval: true });`, errors: [['evaluated', 1]] },
            { code: `new globalThis.SharedWorker(new URL('data:text/javascript,0'));`, errors: [['evaluated', 1]] },
            { code: `new Worker(new URL(URL.createObjectURL(new Blob(['self.close()']))));`, errors: [['evaluated', 1]] },
            { code: `import { Worker } from 'node:worker_threads'; import { URL } from 'node:url'; new Worker(URL.parse('data:text/javascript,0')!);`, errors: [['evaluated', 1]] },
            { code: 'new Worker(`data:text/javascript,${encodeURIComponent(body)}`);', errors: [['evaluated', 1]] },
            { code: `import * as threads from 'worker_threads'; new threads.Worker(source, { eval: 1 });`, errors: [['evaluated', 1]] },
            { code: `import { Worker } from 'node:worker_threads';\nnew Worker(body, { eval: !false });`, errors: [['evaluated', 2]] },
            { code: `const scheme = 'data:';\nnew SharedWorker(scheme + mediaType + ',' + content);`, errors: [['evaluated', 2]] },
        ],
    },
    'no-render-intl-allocation': {
        valid: [
            `import { Html } from 'effect/ui/html'; const fmt = new Intl.NumberFormat('en'); Html.component('a').make({ update: (m) => m, view: (h, m) => h.span(fmt.format(m)) });`,
            `import { Html } from 'effect/ui/html'; const cache = new Map(); Html.component('a').make({ update: (m) => m, view: (h) => cache.getOrInsertComputed(h.props.locale, (tag) => new Intl.Segmenter(tag)) });`,
            `import { Function } from 'effect'; import { Html } from 'effect/ui/html'; const format = Function.memoize((opts: Intl.NumberFormatOptions) => new Intl.NumberFormat('en', opts)); Html.component('a').make({ update: (m) => m, view: (h) => format(h.props.opts) });`,
            `import { Html } from 'effect/ui/html'; Html.component('a').make({ init: () => new Intl.NumberFormat('en'), update: (m) => m, view: (h) => h.div() });`,
            `import { Html } from 'effect/ui/html'; Html.component('a').make({ view: (h) => subscribe(() => new Intl.NumberFormat('en')) });`,
            `import { Html } from 'effect/ui/html'; Html.component('a').make({ view: (h) => h.div(new Intl.Locale(h.props.locale).language) });`,
            `import { Html } from 'effect/ui/html'; const cache = new WeakMap(); Html.component('a').make({ view: (h) => cache.getOrInsertComputed(h.props.settings, ({ locale }) => new Intl.NumberFormat(locale)) });`,
            `import { Html } from 'effect/ui/html'; const fmt = new Intl.NumberFormat('en'); function render(h) { return h.span(fmt.format(1)); } const builder = Html.component('a'); builder.make({ view: render });`,
            `import { Html } from 'effect/ui/html'; const render = () => new Intl.NumberFormat('en'); const spec = { view: render }; spec.view = other; Html.component('a').make(spec);`,
        ],
        invalid: [
            {
                code: `import { Component } from 'effect/ui';\nimport { Html } from 'effect/ui/html';\nHtml.component('a').make({\nupdate: ($, m) => new Intl.PluralRules('en').select(m),\nview: (h, m) => h.span(new Intl.NumberFormat('en').format(m)),\nparts: (p) => ({ label: new Intl.ListFormat('en').format(p.props.items) }) });\nComponent.define('b').logic({\nupdate: ($) => new globalThis.Intl.DateTimeFormat('en').format($.model) });`,
                errors: [
                    ['allocated', 4],
                    ['allocated', 5],
                    ['allocated', 6],
                    ['allocated', 8],
                ],
            },
            {
                code: `import { Html } from 'effect/ui/html';\nHtml.component('a').make({\nview: (h) => {\nconst local = new Map();\nreturn local.getOrInsertComputed(h.props.locale, (tag) => new Intl.Segmenter(tag));\n} });`,
                errors: [['allocated', 5]],
            },
            {
                code: `import { Function } from 'effect'; import { Html } from 'effect/ui/html';\nHtml.component('a').make({ view: (h) => Function.memoize((opts) => new Intl.NumberFormat('en', opts))(h.props.opts) });`,
                errors: [['allocated', 2]],
            },
            {
                code: `import { Function } from 'effect'; import { Html } from 'effect/ui/html';\nHtml.component('a').make({ view: (h) => {\nconst format = Function.memoize((opts) => new Intl.NumberFormat('en', opts));\nreturn format(h.props.opts);\n} });`,
                errors: [['allocated', 3]],
            },
            {
                code: `import { Html } from 'effect/ui/html';\nconst cache = new WeakMap();\nHtml.component('a').make({ view: (h) => cache.getOrInsertComputed({ locale: h.props.locale }, ({ locale }) => new Intl.NumberFormat(locale)) });`,
                errors: [['allocated', 3]],
            },
            {
                code: `import { Html } from 'effect/ui/html';\nHtml.component('a').make({ view: (h) => Intl.NumberFormat(h.props.locale).format(h.props.count) });`,
                errors: [['allocated', 2]],
            },
            {
                code: `import { Array } from 'effect'; import { Html } from 'effect/ui/html';\nHtml.component('a').make({ view: (h) => Array.map(h.props.values, (value) => new Intl.NumberFormat(h.props.locale).format(value)) });`,
                errors: [['allocated', 2]],
            },
            {
                code: `import { Html } from 'effect/ui/html';\nHtml.component('a').make({ view: () => {\nconst format = (n) => new Intl.NumberFormat('en').format(n);\nreturn [0, 1].map((n) => format(n));\n} });`,
                errors: [['allocated', 3]],
            },
            {
                code: `import { Html } from 'effect/ui/html';\nconst format = (n) => new Intl.NumberFormat('en').format(n);\nHtml.component('a').make({ view: () => format(1) });`,
                errors: [['allocated', 2]],
            },
            {
                code: `import { Function } from 'effect'; import { Html } from 'effect/ui/html';\nconst format = Function.memoize((options) => new Intl.NumberFormat('en', options));\nHtml.component('a').make({ view: () => format({ style: 'percent' }) });`,
                errors: [['allocated', 2]],
            },
            { code: `import { Html } from 'effect/ui/html';\nconst Format = globalThis.Intl.NumberFormat;\nconst render = (h) => h.span(new Format().format(1));\nconst spec = { view: render };\nconst builder = Html.component('a'); builder.make(spec);`, errors: [['allocated', 3]] },
            { code: `import { Html } from 'effect/ui/html';\nconst render = (values: readonly number[]) => values.map((value) => new Intl.NumberFormat('de').format(value));\nHtml.component('amounts').make({ view: render });`, errors: [['allocated', 2]] },
            { code: `import { Html } from 'effect/ui/html';\nHtml.component('a').make({ parts: (p) => ({ text: p.part((b) => b.title(new Intl.NumberFormat('en').format(1))) }) });`, errors: [['allocated', 2]] },
            { code: `import { Html } from 'effect/ui/html';\nconst cache = new WeakMap();\nHtml.component('a').make({ view: (h) => cache.getOrInsertComputed(new Intl.Locale(h.props.locale), (locale) => new Intl.NumberFormat(locale)) });`, errors: [['allocated', 3]] },
            {
                code: `import { Function } from 'effect'; import { Html } from 'effect/ui/html';\nconst render = (options) => {\nconst format = Function.memoize((key) => new Intl.NumberFormat('en', key));\nreturn format(options);\n};\nHtml.component('a').make({ view: (h) => render(h.props.options) });`,
                errors: [['allocated', 3]],
            },
        ],
    },
    'no-undetached-listener': {
        valid: [
            `const a = () => { process.on('exit', stop); return () => process.off('exit', stop); }; const b = (signal) => { window.addEventListener('x', run, { signal }); }; process.on('exit', stop);`,
            `const listen = (handler) => { window.addEventListener('focus', handler, { capture: true, passive: true }); return () => globalThis.removeEventListener(\`focus\`, handler, true); };`,
            `const listen = (options) => window.addEventListener('focus', handle, options);`,
            `const listen = () => { document.addEventListener('focus', handle, { once: true }); process.once('exit', handle); };`,
            `const listen = () => { const controller = new AbortController(); addEventListener('focus', handle, { signal: controller.signal }); return () => controller.abort(); };`,
            `const listen = () => { const signal = AbortSignal.timeout(100); window.addEventListener('focus', handle, { signal }); };`,
            `const listen = () => { const kind = 'focus'; window.addEventListener(kind, handle); return () => window.removeEventListener('focus', handle, { passive: true }); };`,
            `const listen = () => { window.addEventListener('focus', function handle() { window.removeEventListener('focus', handle); }); };`,
            `const listen = (window) => window.addEventListener('focus', handle); widget.off('focus', () => true);`,
            `const listen = () => { window.addEventListener('focus', null); document.addEventListener('focus', undefined); };`,
            `const listen = (handle) => { const same = handle; window.addEventListener('focus', same); return () => window.removeEventListener('focus', handle); };`,
            `import proc from 'node:process'; const listen = (handler) => { proc.on('exit', handler); return () => process.off('exit', handler); };`,
            `const host = window; const listen = (handler) => { host.addEventListener('focus', handler); return () => self.removeEventListener('focus', handler); };`,
            `const listen = (handler) => { navigation.addEventListener('navigate', handler); return () => window.navigation.removeEventListener('navigate', handler); };`,
            `import * as p from 'node:process'; const listen = (handle) => { p.default.on('exit', handle); return () => process.off('exit', handle); };`,
        ],
        invalid: [
            {
                code: `const a = () => {\nprocess.on('exit', stop); };\nprocess.off('x', () => stop());`,
                errors: [
                    ['attached', 2],
                    ['unmatched', 3],
                ],
            },
            {
                code: `const listen = (handler) => {\nwindow.addEventListener('focus', handler);\nreturn () => document.removeEventListener('focus', handler); };`,
                errors: [['attached', 2]],
            },
            {
                code: `const listen = (handler) => {\nwindow.addEventListener('focus', handler);\nreturn () => window.removeEventListener('blur', handler); };`,
                errors: [['attached', 2]],
            },
            {
                code: `const listen = (handler) => {\nwindow.addEventListener('focus', handler, true);\nreturn () => window.removeEventListener('focus', handler, { capture: false }); };`,
                errors: [['attached', 2]],
            },
            {
                code: `const listen = (handler) => {\nwindow.addEventListener('focus', handler);\nreturn (handler) => window.removeEventListener('focus', handler); };`,
                errors: [['attached', 2]],
            },
            {
                code: `const listen = (signal) => {\nwindow.addEventListener('focus', handle, { signal: undefined, once: false });\ndocument.addEventListener('focus', handle, { signal, ...other, signal: null, once: false });\nprocess.on('exit', handle, { once: true, signal });\n};`,
                errors: [
                    ['attached', 2],
                    ['attached', 3],
                    ['attached', 4],
                ],
            },
            {
                code: `const listen = () => {\nconst controller = new AbortController();\nwindow.addEventListener('focus', handle, { signal: controller.signal });\ndocument.addEventListener('focus', handle, { signal: new AbortController().signal });\n};`,
                errors: [
                    ['attached', 3],
                    ['attached', 4],
                ],
            },
            {
                code: `import proc from 'node:process';\nconst listen = (handler) => {\nproc.prependListener('exit', handler);\nreturn () => process.removeListener('beforeExit', handler); };`,
                errors: [['attached', 3]],
            },
            {
                code: `const host = window; const options = { signal: null };\nconst listen = () => host.addEventListener('focus', handle, options);`,
                errors: [['attached', 2]],
            },
            {
                code: `const listen = () => {\nconst controller = new AbortController();\nvoid controller.abort;\nwindow.addEventListener('focus', handle, { signal: controller.signal });\n};`,
                errors: [['attached', 4]],
            },
            { code: `window.removeEventListener('blur', () => refresh());`, errors: [['unmatched', 1]] },
            { code: `const listen = () => globalThis.visualViewport?.addEventListener('resize', refresh);`, errors: [['attached', 1]] },
            { code: `import * as p from 'node:process';\nconst listen = () => p.default.prependListener('exit', stop);`, errors: [['attached', 2]] },
            { code: `window.removeEventListener('focus', stable);\nexport const install = () => window.addEventListener('focus', stable);`, errors: [['attached', 2]] },
        ],
    },
    'pure-ui-callback': {
        valid: [
            `import { Html } from 'effect/ui/html'; import { Effect } from 'effect'; Html.component('ok').make({ view: () => h.button.on('click', () => setTimeout(run, 50)), update: () => task.pipe(Effect.map(read)) });`,
            `import { Html } from 'effect/ui'; Html.component('a').make({ update: (model) => model, view: (model) => h.div(model) }); document.title;`,
            `import { Html } from 'effect/ui/html'; const Widget = { of: <A>(schema: A) => Html.component('a').make({ update: (m) => m, view: (h) => h.div() }) }; export { Widget };`,
            `import { Html, HtmlKeyboard } from 'effect/ui/html'; const KEYS = HtmlKeyboard.shortcuts([{ key: 'Escape', message: Msg.Close() }]); Html.component('a').make({ view: (h) => h.div.on('keydown', KEYS) });`,
            `import { Html, HtmlKeyboard } from 'effect/ui/html'; Html.component('a').make({ view: (h, model) => h.div.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Enter', message: Msg.Select({ id: model.id }) }])) });`,
            `import { Html, HtmlKeyboard } from 'effect/ui/html'; Html.component('a').make({ parts: (p, model) => { const active = model.id; return { root: p.part((b) => b.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Enter', message: Msg.Select({ id: active }) }]))) }; } });`,
            `import { Html, HtmlKeyboard } from 'effect/ui/html'; Html.component('a').make({ view: function (h) { return h.div.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Escape', message: this.close() }])); } });`,
            `import { Html } from 'effect/ui/html'; Html.component('a').make({ view: (h) => h.button.on('click', () => ({ _tag: 'Opened', url: document.location.href })) });`,
            `import { Html } from 'effect/ui/html'; const spec = { view: () => document.title, ...other }; Html.component('a').make(spec);`,
            `import { Html } from 'effect/ui/html'; const view = () => document.title; const spec = { view }; spec.view = other; Html.component('a').make(spec);`,
            `import { Effect } from 'effect'; import { Html } from 'effect/ui/html'; Html.component('a').make({ view: (h) => h.button.on('click', () => Effect.runSyncWith(ctx)(task)) });`,
            `import { Effect } from 'effect'; import { Html } from 'effect/ui/html'; Html.component('a').make({ view: (h) => h.div(String(typeof Effect.runSync)) });`,
        ],
        invalid: [
            {
                code: `import { Html } from 'effect/ui/html'; import { Effect as Fx, pipe } from 'effect'; Html.component('clock').make({\nview: () => new WebSocket(url),\nupdate: () => pipe(task, Fx.runSync),\ninit: () => globalThis.setTimeout(start, 1),\nonPropsChange: () => addEventListener('resize', resize) });`,
                errors: [
                    ['ambient', 2],
                    ['run', 3],
                    ['ambient', 4],
                    ['ambient', 5],
                ],
            },
            {
                code: `import { Effect } from 'effect';\nimport { Html, Mount } from 'effect/ui';\nHtml.component('a').make({\nupdate: () => Effect.runSync(run),\nview: () => document.title,\nhead: () => Mount.make(f),\nparts: () => window.innerWidth });`,
                errors: [
                    ['run', 4],
                    ['global', 5],
                    ['definition', 6],
                    ['global', 7],
                ],
            },
            {
                code: `import { Component } from 'effect/ui';\nimport { Html } from 'effect/ui/html';\nconst makeWidget = (sink: unknown) => Html.component('a').make({ view: () => sink });\nfunction makePanel() { return Component.define('b').make({ view: () => null }); }`,
                errors: [
                    ['factory', 3],
                    ['factory', 4],
                ],
            },
            {
                code: `import { Html, HtmlKeyboard } from 'effect/ui/html';\nHtml.component('a').make({\nview: (h) => h.div.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Escape', message: Msg.Close() }])),\nparts: (p) => ({ root: p.part((b) => b.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Enter', message: Msg.Submit() }]))) }) });`,
                errors: [
                    ['shortcuts', 3],
                    ['shortcuts', 4],
                ],
            },
            {
                code: `import { Html, HtmlKeyboard } from 'effect/ui/html';\nHtml.component('a').make({\nview: (h) => h.div.on('keydown', HtmlKeyboard.shortcuts([{ /* this */ key: 'Escape', message: Msg.Note({ text: 'this' }) }])) });`,
                errors: [['shortcuts', 3]],
            },
            {
                code: `import { Html } from 'effect/ui/html';\nfunction read() { return globalThis.document.title; }\nconst spec = { view: () => read(), update: { Press: () => Date.now() } };\nconst builder = Html.component('a'); builder.make(spec);`,
                errors: [
                    ['global', 2],
                    ['ambient', 3],
                ],
            },
            { code: `import { Html } from 'effect/ui/html';\nHtml.component('a').make({ parts: (p) => ({ header: p.part((b) => b.title(document.title)) }) });`, errors: [['global', 2]] },
            { code: `import { Html } from 'effect/ui/html';\nconst draw = () => Array.from([1], () => Math.random());\nHtml.component('a').make({ view: draw });`, errors: [['ambient', 2]] },
            { code: `import { Html } from 'effect/ui/html';\nconst draw = (rows: readonly string[]) => rows.map(() => Date.now());\nHtml.component('a').make({ view: draw });`, errors: [['ambient', 2]] },
            { code: `import { Effect } from 'effect'; import { Html } from 'effect/ui/html';\nconst run = Effect.runSyncWith(ctx);\nHtml.component('a').make({ update: { Save: () => run(task) } });`, errors: [['run', 3]] },
        ],
    },
};

// --- [COMPOSITION] ---------------------------------------------------------------------

RuleTester.describe = (name, cases) => {
    describe(name, () => {
        cases();
    });
};
RuleTester.it = it;
const tester = new RuleTester({ languageOptions: { sourceType: 'module', parserOptions: { lang: 'ts' } } });
Record.toEntries(CASES).forEach(([name, { valid, invalid }]) => {
    const rule = plugin.rules[name];
    ok(rule !== undefined, `Oxlint cannot load the registered Taraz rule ${name}`);
    tester.run(name, rule, {
        valid: [...valid],
        invalid: invalid.map(({ errors, output = null, ...input }) => ({ ...input, output, errors: errors.map(([messageId, line, suggestions]) => ({ messageId, line, ...(suggestions !== undefined && { suggestions }) })) })),
    });
});

it('loads the exported Oxlint config and enables every specified Taraz rule as an error', () => {
    const oxlint = fileURLToPath(new URL('bin/oxlint', import.meta.resolve('oxlint/package.json')));
    const config = fileURLToPath(import.meta.resolve('oxlint-plugin-taraz/plugin.config'));
    const output = execFileSync(process.execPath, [oxlint, '--config', config, '--print-config'], { encoding: 'utf-8' });
    const printed = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ jsPlugins: Schema.Array(Schema.String), rules: Schema.Record(Schema.String, Schema.Unknown) })))(output);
    const expected = Record.fromIterableWith(Record.keys(CASES), (name) => [`taraz/${name}`, 'deny']);

    expect(printed.jsPlugins).toStrictEqual([fileURLToPath(import.meta.resolve('oxlint-plugin-taraz'))]);
    expect(Record.filter(printed.rules, (_, rule) => rule.startsWith('taraz/'))).toStrictEqual(expected);
});

it('runs Taraz beside native TypeScript and Effect diagnostics in the workspace config', () => {
    using project = mkdtempDisposableSync(join(import.meta.dirname, 'lint-'));
    const input = join(project.path, 'program.ts');
    writeFileSync(
        input,
        `import { Console, Effect } from 'effect';

Effect.runPromise(Effect.fail(new Error('missing')));
const failure = new Error('local');
export const missing = Effect.fail(failure);
export const emit = Effect.forEach(['a'], Console.log);
`,
    );
    const oxlint = fileURLToPath(new URL('bin/oxlint', import.meta.resolve('oxlint/package.json')));
    const run = spawnSync(process.execPath, [oxlint, '--format', 'json', input], { cwd: new URL('../../../../../', import.meta.url), encoding: 'utf-8' });
    const result = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ diagnostics: Schema.Array(Schema.Struct({ code: Schema.String })) })))(run.stdout);

    expect(result.diagnostics.map(({ code }) => code)).toStrictEqual(expect.arrayContaining(['typescript(no-floating-promises)', 'effecttsgo(global-error-in-effect-failure)', 'taraz(no-error-alias-in-failure)', 'taraz(no-field-in-log-message)']));
});
