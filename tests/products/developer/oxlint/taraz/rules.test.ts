import { isAbsolute } from 'node:path';
import { Record } from 'effect';
import plugin from 'oxlint-plugin-taraz';
import config from 'oxlint-plugin-taraz/plugin.config';
import { RuleTester } from 'oxlint/plugins-dev';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CASES: Record.ReadonlyRecord<
    string,
    {
        readonly valid: readonly string[];
        readonly invalid: readonly { readonly code: string; readonly errors: readonly (readonly [messageId: string, line: number, suggestions?: RuleTester.ErrorSuggestion[] | null])[]; readonly output?: string }[];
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
        ],
        invalid: [
            {
                code: `import { a as b } from 'x';\nconst { left: first } = pair;\nconst c = first;\nexport { c as d };`,
                errors: [
                    ['aliased', 1],
                    ['aliased', 2],
                    ['aliased', 3],
                    ['aliased', 4],
                ],
            },
            { code: `type Requirements = Registry.Service;\ntype Own<A> = Registry.Entry;`, errors: [['aliased', 1]] },
            { code: `import { Effect } from 'effect';\nconst operation = Effect.map; compose(operation, operation);`, errors: [['aliased', 2]] },
            { code: `import * as FX from 'effect/Effect';\nconst operation = FX['map']; compose(operation, operation);`, errors: [['aliased', 2]] },
        ],
    },
    'no-packed-binding': {
        valid: [`const [head, ...tail] = list;`, `const [a, b] = [...left, ...right];`, `const [a, b] = yield$(run);`, `const [first, ...rest] = [head, second, third];`, `const [{ id }, text = defaultText] = [record, raw];`],
        invalid: [
            { code: `const [a, b] = [1, two()] as const;`, errors: [['packed', 1]] },
            { code: `const read = () => first;\nconst [first, second] = [1, read()];`, errors: [['packed', 2]] },
            { code: `const [name] = [reader.text(), reader.text()];`, errors: [['dropped', 1]] },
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
        ],
        invalid: [
            {
                code: `const LABEL = 'x';\nconst twice = (n: number) => n * 2;\ntype Size = { readonly width: number };\nexport const a = (size: Size) => twice(size.width) + LABEL;`,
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
            { code: `const list = <A>(a: A) => [a]; export const b = list(1);`, errors: [['singleUse', 1]] },
            { code: `import { Schema } from 'effect'; const KEYS = ['a', 'b'] as const; export const S = Schema.Literals(KEYS);`, errors: [['singleUse', 1]] },
            { code: `const hint = 'use strict';\nhint;\nconnect();`, errors: [['singleUse', 1, null]] },
            { code: `connect()\nconst label = 'x';\n[1].map(() => label);`, errors: [['singleUse', 2, null]] },
            { code: 'const label = `x`;\nconnect()\nlabel.trim();', errors: [['singleUse', 1, null]] },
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
        valid: [`list.filter((each) => other.indexOf(each) === -1);`, `list.filter((each, index) => index === 0);`],
        invalid: [{ code: `list.filter((each, index) => list.indexOf(each) === index);`, errors: [['scan', 1]] }],
    },
    'no-growing-array-in-reduce': {
        valid: [
            `import { Array } from 'effect'; Array.reduce(rows, { current: [], previous: [] }, (state, row) => ({ current: [row], previous: [...state.current, row] }));`,
            `import { Array } from 'effect'; Array.reduce(rows, { recent: [] }, ({ recent }, row) => ({ recent: [...recent, row].slice(-4) }));`,
            `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, ({ kept }, row) => ({ kept: [...kept, row], ...override }));`,
            `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, ({ kept }, row) => ({ kept: [...kept] }));`,
            `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, ({ kept }, row) => { kept.length = 0; return { kept: [...kept, row] }; });`,
            `import { Array } from 'effect'; Array.reduce(rows, { kept: [] }, (state, row) => ({ kept: ask((state) => [...state.kept, row]) }));`,
            `const Array = { reduce }; Array.reduce(rows, { kept: [] }, ({ kept }, row) => ({ kept: [...kept, row] }));`,
        ],
        invalid: [
            {
                code: `import { Array, Effect, Option } from 'effect';\nArray.reduce(rows, { kept: [] }, (state, row) => ({ ...state, kept: [...state.kept, row] }));\nArray.reduce({ kept: [] }, ({ kept: earlier }, row) => ({ kept: [row, ...earlier] }))(rows);\nEffect.reduce(rows, () => ({ kept: [] }), ({ kept }, row) => Option.match(read(row), { onNone: () => Effect.succeed({ kept }), onSome: (value) => Effect.map(expand(value), (one) => { return { kept: [...kept, one] }; }) }));`,
                errors: [
                    ['growing', 2],
                    ['growing', 3],
                    ['growing', 4],
                ],
            },
        ],
    },
    'no-two-pass-array': {
        valid: [
            `import { Array } from 'effect'; const a = Array.take(Array.sort(list, order), 2); const b = list.toSorted()[index];`,
            `import { Array, pipe } from 'effect'; const a = Array.getSomes(xs); const b = pipe(xs, Array.filter(keep), Array.getSomes); const c = Array.filterMap(xs, read);`,
            `import { Array } from 'effect'; Array.getSomes(Iterator.from(rows).map(read));`,
            `const list = [3, 1]; const first = list.sort()[0]; save(list, first);`,
            `const cache = { toSorted: render }; cache.toSorted()[0];`,
            `import { Array } from 'effect'; helper.at(Array.sort(list, order), 0); [3, 1].toSorted()['head'];`,
            `new Map([...rows].map((row, index, list) => [index, list.length - row]));`,
            `function setup(Map) { return new Map([...keys].map((key) => [key, key])); }`,
            `import { Record } from 'effect'; const a = Record.getSomes(record);`,
        ],
        invalid: [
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
                errors: [
                    ['iterator', 3],
                    ['iterator', 4],
                ],
            },
        ],
    },
    'no-joined-key': {
        valid: [`const id = \`\\0virtual:\${name}\`; const row = \`\${a}/\${b}\`; text.split('\\0');`],
        invalid: [
            {
                code: `const key = \`\${a}\\0\${b}\`;\n[a, b].join('\\0');`,
                errors: [
                    ['joined', 1],
                    ['joined', 2],
                ],
            },
        ],
    },
    'no-range-by-last-index': {
        valid: [`import { Array } from 'effect'; Array.range(1, n); Array.range(0, n);`],
        invalid: [{ code: `import { Array } from 'effect'; Array.range(0, n - 1);`, errors: [['range', 1]] }],
    },
    'no-guarded-unwrap': {
        valid: [
            `import { Option } from 'effect'; const read = (x) => Option.isSome(x) ? list.map((x) => x.value) : [];`,
            `import { Option } from 'effect'; const read = () => Option.isSome(next()) ? next().value : null;`,
            `import { Option } from 'effect'; const read = (x) => Option.isSome(x) ? true : x.value;`,
            `import { Result } from 'other'; const read = (x) => Result.isSuccess(x) ? x.success : null;`,
            `import { Option } from 'effect'; function* read(x) { return Option.isSome(x) ? yield* inspect(x.value) : 0; }`,
        ],
        invalid: [
            { code: `import { Option } from 'effect';\nconst read = (x) => Option.isNone(x) ? fallback : x.value.name;`, errors: [['unwrapped', 2]] },
            { code: `import { Result } from 'effect';\nconst read = (x) => !Result.isFailure(x) ? fallback : x.failure;`, errors: [['unwrapped', 2]] },
            { code: `import { isSuccess } from 'effect/Exit';\nconst read = (x) => isSuccess(x) ? f(x.value) : fallback;`, errors: [['unwrapped', 2]] },
            { code: `import { Option } from 'effect';\nconst read = (x) => Option.isSome(x) ? x.value : undefined;`, errors: [['direct', 2]] },
            { code: `import { Result } from 'effect';\nconst read = (x) => !Result.isSuccess(x) ? null : x.success;`, errors: [['direct', 2]] },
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
        ],
        invalid: [{ code: `const a = (() => 1)();`, errors: [['invoked', 1]] }],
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
                errors: [
                    ['value', 2],
                    ['host', 6],
                ],
            },
            {
                code: `import { Effect } from 'effect';\nexport const f = Effect.fnUntraced(function* (dryRun: boolean) {\nif (dryRun) { return yield* Effect.log('dry'); }\nif (changed) { yield* write; }\n});\nexport const g = Effect.sync(() => {\nif (ready) { start(); }\n});`,
                errors: [
                    ['effect', 3],
                    ['effect', 4],
                ],
            },
            { code: `import { Effect } from 'effect';\nif (import.meta.main) { run(Effect.succeed(1)); } else { load(); }`, errors: [['effect', 2]] },
            { code: `import { Deferred } from 'effect';\nexport const choose = () => { if (Deferred.isDoneUnsafe(ready)) { return 'ready'; } return 'waiting'; };`, errors: [['value', 2]] },
            { code: `import { Deferred } from 'effect';\nregister({ onAdd: () => { if (ready()) { run(Deferred.succeed(opened, true)); } } });`, errors: [['effect', 2]] },
            { code: `items.forEach((item) => {\nif (item.ok) { report(item); }\n});`, errors: [['traversal', 2]] },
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
            { code: `import { Array } from 'effect';\nconst copy = Array.fromIterable(source);\ncopy.reverse();`, errors: [['mutation', 3]] },
            { code: `export const use = (items: readonly number[]) => { const copy = items.map(f); copy.reverse(); };`, errors: [['mutation', 1]] },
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
        ],
        invalid: [
            {
                code: `import { Effect } from 'effect';\nfunction* f() {\n    yield* Effect.when(fail, Effect.succeed(a > 1));\n    yield* fail.pipe(Effect.when(Effect.succeed(b)));\n}`,
                errors: [
                    ['when', 3],
                    ['when', 4],
                ],
            },
            { code: `import { Option } from 'effect';\nconst choose = (value, ready) => Option.liftPredicate(value, () => ready);`, errors: [['ignored', 2]] },
            { code: `import { Option } from 'effect';\nexport const select = (option, ready) => option.pipe(Option.filter(() => ready));`, errors: [['ignored', 2]] },
            { code: `import { constFalse, Option } from 'effect';\nOption.filter(value, constFalse);`, errors: [['ignored', 2]] },
        ],
    },
    'prefer-if-statement': {
        valid: [
            `import { Array, Function, Option } from 'effect'; run(test ? act : Function.constVoid); const a = Option.map(x, act); Option.match(x, { onNone: () => skip(), onSome: act }); const run = () => Option.match(x, { onNone: () => undefined, onSome: read }); Array.match(xs, { onEmpty: () => 0, onNonEmpty: sum });`,
            `import { Function, Option } from 'effect'; const result = Option.match(x, { onNone: Function.constVoid, onSome: length }); consume(result);`,
            `import { Function } from 'effect'; const value = (empty ? Function.constVoid : read)(); consume(value);`,
            `import { Array, Function } from 'effect'; Array.match(items, { onEmpty: Function.constVoid, ...handlers });`,
            `import { Array, Function } from 'effect'; const choices = { onNone: Function.constVoid, onEmpty: initialize, onNonEmpty: read }; Array.match(items, choices);`,
        ],
        invalid: [
            {
                code: `import { Array, Function, Option, UndefinedOr } from 'effect';\nOption.map(x, act);\nx.pipe(Option.filter(test), Option.tap(act));\nOption.match(x, { onNone: () => undefined, onSome: act });\nconst run = () => { UndefinedOr.match(x, { onUndefined: Function.constVoid, onDefined: act }); };\nArray.match(xs, { onEmpty: () => {}, onNonEmpty: act });\n(test ? Function.constVoid : () => act())();`,
                errors: [
                    ['statement', 2],
                    ['statement', 3],
                    ['statement', 4],
                    ['statement', 5],
                    ['statement', 6],
                    ['statement', 7],
                ],
            },
        ],
    },
    'prefer-undefined-or': {
        valid: [
            `import { Option } from 'effect'; export const a = Option.fromUndefinedOr(x).pipe(Option.filter(test), Option.match({ onNone, onSome }));`,
            `import { Option } from 'effect'; const a = Option.match(Option.fromNullishOr(value), { onNone, onSome });`,
            `import { Option } from 'effect'; const a = Option.fromNullishOr(value).pipe(Option.map(project), Option.getOrUndefined);`,
        ],
        invalid: [
            { code: `import { Option } from 'effect';\nconst a = Option.match(Option.fromUndefinedOr(x), { onNone, onSome });`, errors: [['wrapped', 2]] },
            { code: `import { Option } from 'effect';\nconst a = Option.getOrUndefined(Option.fromUndefinedOr(open()));`, errors: [['direct', 2]] },
            { code: `import { Option, pipe } from 'effect';\nconst a = pipe(value, Option.fromNullishOr, Option.getOrUndefined);`, errors: [['nullish', 2]] },
            { code: `import { Option } from 'effect';\nconst a = Option.getOrNull(Option.fromUndefinedOr(open()));`, errors: [['nullish', 2]] },
            { code: `import { Option } from 'effect';\nconst a = Option.fromUndefinedOr(value).pipe(Option.map(project), Option.getOrUndefined);`, errors: [['mapped', 2]] },
        ],
    },
    'single-export': {
        valid: [
            `export type Entry = string; export const Entry = parse;`,
            `import { entry } from 'host'; export { entry }; export const run = start();`,
            `import { Context } from 'effect'; export class Cache extends Context.Service<Cache>()('Cache', { make: open }) {}`,
            `export function read(input: string): string; export function read(input: number): number; export function read(input: string | number) { return input; }`,
        ],
        invalid: [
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
            `const a = (n: number): number => (n > 0 ? a(n - 1) : 0); const X = { a, b: Owner.b } as const; export { X };`,
            `const a = 1; const X = { a, twice: a * 2 } as const; export { X };`,
            `const { A, B } = make(); const c: Set<number> = new Set(); const X = { A, B, c }; export { X };`,
            `export class Transform { readonly #device = open(); get inputChannels() { return this.#device.inputChannels; } }`,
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
            `import { read } from 'io'; export const X = Object.assign({ set read(operation) { register(operation); } }, { read });`,
            `import { read } from 'io'; export class X { private static options = { read }; }`,
            `import { read } from 'io'; export const X = { read, ...overrides };`,
            `import { read } from 'io'; export const X = { set read(path: string) { use(path); }, get read() { return wrap(read); } };`,
        ],
        invalid: [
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
                errors: [
                    ['local', 4, [{ messageId: 'inline', output: `import { b, Owner } from 'x';\n\nconst X = {\n    a: () => 1,\n    b,\n    c: Owner.c,\n} as const;\nexport { X };` }]],
                    ['imported', 5],
                    ['forwarded', 6],
                ],
            },
            {
                code: `export class Transform { readonly device = open();\nget inputChannels() { return this.device.inputChannels; } }`,
                errors: [['forwarded', 2, null]],
            },
            {
                code: `export class Transform { constructor(readonly device: Device) {}\nget inputChannels() { return this.device.inputChannels; } }`,
                errors: [['forwarded', 2, null]],
            },
            {
                code: `const inputChannels = readChannels();\nexport const transform = { inputChannels, profile: updateProfile() };`,
                errors: [['local', 2, [{ messageId: 'inline', output: `\nexport const transform = { inputChannels: readChannels(), profile: updateProfile() };` }]]],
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
                errors: [['local', 2, [{ messageId: 'inline', output: `\nexport const transform = { inputChannels: (prepare(), readChannels()) };` }]]],
            },
        ],
    },
    'no-dropped-tracer-logger': {
        valid: [`import { Logger } from 'effect'; Logger.layer([Logger.consoleJson]);`, `import { Logger } from 'effect'; import { NodeSdk } from '@effect/opentelemetry'; NodeSdk.layer(f); Logger.layer([Logger.consoleJson, Logger.tracerLogger]); Logger.layer([a], { mergeWithExisting: true });`],
        invalid: [{ code: `import { Logger } from 'effect';\nimport { NodeSdk } from '@effect/opentelemetry';\nNodeSdk.layer(f);\nLogger.layer([Logger.consoleJson]);`, errors: [['dropped', 4]] }],
    },
    'no-eager-acquire': {
        valid: [
            `import { Effect } from 'effect'; const capture = (host) => Effect.acquireRelease(Effect.succeed(host), detach);`,
            `import { Effect } from 'effect'; Effect.acquireUseRelease(Effect.sync(() => new Session()), use, close);`,
            `import { Effect } from 'effect'; Effect.acquireRelease(Effect.succeed(host.client), detach);`,
            `import { Effect } from 'effect'; const connect = (Effect) => Effect.acquireRelease(Effect.succeed(new Session()), close);`,
            `import { Effect } from 'effect'; Effect.acquireRelease(Effect.succeed(shared.lookup()), release);`,
            `import { Effect } from 'effect'; Effect.acquireRelease(Effect.succeed(new URL(address)), record);`,
            `import { Effect } from 'effect'; const scope = (Worker) => Effect.acquireRelease(Effect.succeed(new Worker(metadata)), detach);`,
        ],
        invalid: [
            {
                code: `import { Effect } from 'effect';\nEffect.acquireRelease(Effect.succeed(new Worker(url)), terminate);\nconst worker = new Worker(url);\nEffect.acquireUseRelease(Effect.sync(() => worker), dispatch, terminate);`,
                errors: [
                    ['eager', 2],
                    ['eager', 4],
                ],
            },
            {
                code: `import { acquireRelease, succeed } from 'effect/Effect';\nimport { openSync as fd } from 'node:fs';\nconst alreadyOpen = succeed(fd(path, 'r'));\nacquireRelease(alreadyOpen, close);`,
                errors: [['eager', 3]],
            },
            {
                code: `import { Effect } from 'effect';\nimport { Worker as Thread } from 'node:worker_threads';\nconst started = new Thread(file);\nconst held = started;\nconst acquire = Effect.succeed(held);\nconst initial = acquire;\nEffect.acquireRelease(initial, terminate);`,
                errors: [['eager', 5]],
            },
        ],
    },
    'no-field-in-log-message': {
        valid: [`import { Effect } from 'effect'; Effect.logInfo('started', cause);`],
        invalid: [{ code: `import { Effect } from 'effect';\nEffect.logInfo('started', { port });`, errors: [['field', 2]] }],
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
        ],
        invalid: [
            {
                code: `import { Array, Effect, Stream } from 'effect';\nEffect.map(Stream.runCollect(s), (rows) => rows.length);\ns.pipe(Stream.runCollect, Effect.map(Array.join('')));\nfunction* f() { return [...(yield* Stream.runCollect(s))]; }`,
                errors: [
                    ['folded', 2],
                    ['folded', 3],
                    ['copied', 4],
                ],
            },
            {
                code: `import { Stream as S, pipe } from 'effect';\nconst ticks = S.tick(10);\npipe(ticks, S.map(read), S.take(Infinity), S.runCollect);\nS.runCollect(S.take(S.iterate(1, next), Number.POSITIVE_INFINITY));\nS.fromEventListener(target, 'change').pipe(S.takeWhile(() => true), S.runCollect);\nfunction* f() { return Array.from(yield* rows.pipe(S.runCollect)); }`,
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
        ],
        invalid: [
            { code: `import { Effect } from 'effect';\nEffect.scoped(Effect.forkScoped(work));`, errors: [['closed', 2]] },
            { code: `import { Effect, pipe } from 'effect';\npipe(work, Effect.forkScoped({ uninterruptible: false }), Effect.scoped);`, errors: [['closed', 2]] },
            { code: `import { forkScoped, scoped, sync } from 'effect/Effect';\nsync(run).pipe(forkScoped, scoped);`, errors: [['closed', 2]] },
            { code: `import * as FX from 'effect/Effect';\nFX.scoped(FX.forkScoped({ startImmediately: false })(work));`, errors: [['closed', 2]] },
            { code: `import { Effect } from 'effect';\nEffect.scoped(Effect.asVoid(Effect.forkScoped(work, undefined)));`, errors: [['closed', 2]] },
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
        valid: ['const a = `${import.meta.dirname}/**/*.ts`; const b = join(import.meta.dirname, "x"); const c = `https://${host}/x`;'],
        invalid: [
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
        valid: [`import { Effect } from 'effect'; host.on('x', () => Effect.runFork(run)); Effect.runPromise(Effect.gen(function* () { yield* run; }));`],
        invalid: [
            {
                code: `import { Effect, Stream } from 'effect';\nEffect.map(a, () => Effect.runSync(b));\nEffect.tryPromise({ try: () => Effect.runPromise(b), catch: f });\nStream.map(s, () => Effect.runFork(b));`,
                errors: [
                    ['nested', 2],
                    ['nested', 3],
                    ['nested', 4],
                ],
            },
        ],
    },
    'no-piped-uninterruptible-fork': {
        valid: [`import { Effect } from 'effect'; Effect.forkChild(run, { uninterruptible: true }); Effect.uninterruptible(run).pipe(Effect.map(f));`],
        invalid: [
            {
                code: `import { Effect } from 'effect';\nEffect.forkChild(Effect.uninterruptible(run));\nrun.pipe(Effect.uninterruptible, Effect.forkDetach);`,
                errors: [
                    ['late', 2],
                    ['late', 3],
                ],
            },
        ],
    },
    'no-promise-in-callback': {
        valid: [`import { Effect } from 'effect'; Effect.callback((resume) => { host.once('x', () => resume(Effect.void)); });`],
        invalid: [{ code: `import { Effect } from 'effect';\nEffect.callback((resume) => {\nrun().then((n) => resume(Effect.succeed(n))); });`, errors: [['settled', 3]] }],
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
            { code: `import { Effect } from 'effect';\nconst open = Effect.sync(load);\nEffect.gen(function* () { const row = yield* open; return row.count; });`, errors: [['project', 3]] },
            { code: `import { gen, sync } from 'effect/Effect';\nconst open = sync(load);\nuse(gen(function* () { const { count } = yield* open; return { count }; }));`, errors: [['project', 3]] },
            { code: `import * as FX from 'effect/Effect';\nfunction project() { const open = FX.sync(load);\nreturn FX.gen(function* () { const row = yield* open; return row; }); }`, errors: [['identity', 3]] },
            { code: `import { Effect } from 'effect';\nfunction project(open: Effect.Effect<Row>) { return Effect.gen(function* () { const row = yield* open; return row.count; }); }`, errors: [['project', 2]] },
        ],
    },
    'no-run-outside-program': {
        valid: [`import { NodeRuntime } from '@effect/platform-node'; NodeRuntime.runMain(program);`, `import { NodeRuntime } from '@effect/platform-node'; export const a = 1; if (import.meta.main) { NodeRuntime.runMain(a); }`],
        invalid: [
            { code: `import { NodeRuntime } from '@effect/platform-node';\nexport const start = () => NodeRuntime.runMain(program);`, errors: [['outside', 2]] },
            { code: `import { NodeRuntime } from '@effect/platform-node';\nexport const a = 1;\nNodeRuntime.runMain(a);`, errors: [['outside', 3]] },
            { code: `import { NodeRuntime } from '@effect/platform-node';\nNodeRuntime.runMain(program);\nstart();`, errors: [['outside', 2]] },
            { code: `import { NodeRuntime } from '@effect/platform-node';\nqueueMicrotask(() => NodeRuntime.runMain(program));`, errors: [['outside', 2]] },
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
            `import { Effect } from 'effect'; Effect.promise(() => fetch(request, { signal: external }));`,
            `import { Effect } from 'effect'; Effect.promise((signal) => fetch('https://example.test', configured(signal))).pipe(Effect.timeout('2 seconds'));`,
            `import { Effect } from 'effect'; const make = (fetch) => Effect.promise(() => fetch('https://example.test'));`,
            `import { Effect } from 'effect'; Effect.promise(() => deferredContainer.fetch('https://example.test'));`,
            `import { Effect } from 'effect'; Effect.promise(() => watchSdk()).pipe(Effect.timeout('2 seconds'));`,
            `import { Effect } from 'effect'; Effect.promise((signal) => fetch(new Request('https://example.test', { signal }), { signal: undefined })).pipe(Effect.timeout(100));`,
        ],
        invalid: [
            {
                code: `import { Effect, pipe } from 'effect';\nEffect.tryPromise(() => globalThis.fetch('https://example.test'));\nEffect.timeout(Effect.promise((signal) => { observe(signal); return fetch('https://example.test'); }), '2 seconds');\npipe(Effect.promise(() => fetch('https://example.test', { signal: external })), Effect.map(convert), Effect.timeoutOption('2 seconds'));\nEffect.promise((signal = external) => fetch('https://example.test', { signal }));`,
                errors: [
                    ['dropped', 2],
                    ['timeout', 3],
                    ['timeout', 4],
                    ['defaulted', 5],
                ],
            },
            {
                code: `import { Effect } from 'effect';\nimport * as fs from 'node:fs/promises';\nimport { setTimeout as wait } from 'node:timers/promises';\nEffect.promise(() => fs.readFile(path, 'utf-8'));\nEffect.timeoutOption('2 seconds')(Effect.promise(() => wait(50)));\nconst load = (url: string) => Effect.promise(() => fetch(url));`,
                errors: [
                    ['dropped', 4],
                    ['timeout', 5],
                    ['dropped', 6],
                ],
            },
            {
                code: `import { Effect } from 'effect';\nEffect.promise((signal) => fetch('https://example.test', { ...{ signal }, ...known, signal: undefined }));\nEffect.promise(() => fetch(new Request('https://example.test')));\nEffect.promise((...signals) => fetch('https://example.test', { signal: signals[0] }));`,
                errors: [
                    ['dropped', 2],
                    ['dropped', 3],
                    ['defaulted', 4],
                ],
            },
            {
                code: `import { Effect } from 'effect';\nEffect.promise((signal) => fetch(new Request('https://example.test', { signal }), { signal: null }));\nEffect.promise((signal) => { observe(signal); return fetch('https://example.test', { signal: AbortSignal.timeout(5_000) }); }).pipe(Effect.timeout(100));\nEffect.promise((signal = fallback) => { const current = signal; const owner = current; return fetch('https://example.test', { signal: owner }); });\nconst short = Effect.timeout(10);\nshort(Effect.promise(() => fetch('https://example.test')));`,
                errors: [
                    ['dropped', 2],
                    ['timeout', 3],
                    ['defaulted', 4],
                    ['timeout', 6],
                ],
            },
        ],
    },
    'error-class-name': {
        valid: [
            `import { Schema } from 'effect'; class ReadError extends Schema.TaggedError<ReadError>()('ReadError', {}) {}`,
            `import { Schema } from 'other'; class Missing extends Schema.TaggedError<Missing>()('Missing', {}) {}`,
            `import { Schema } from 'effect'; class Missing extends choose(Schema.TaggedError) {}`,
        ],
        invalid: [
            { code: `import { Schema } from 'effect';\nclass Missing extends Schema.TaggedError<Missing>()('Missing', {}) {}`, errors: [['suffix', 2]] },
            { code: `import * as Runtime from 'effect';\nconst Base = Runtime.Schema.TaggedError<Missing>()('Missing', {});\nclass Missing extends Base {}`, errors: [['suffix', 3]] },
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
        ],
        invalid: [
            { code: `import { Schema } from 'effect';\nSchema.Union([Schema.Unknown, Schema.String]);`, errors: [['shadowed', 2]] },
            { code: `import { Schema } from 'effect';\nconst members = [Schema.Void, Schema.DateTimeUtcFromString] as const;\nSchema.Union(members, { mode: 'anyOf' });`, errors: [['shadowed', 2]] },
            { code: `import { Schema } from 'effect';\nconst Fallback = Schema.Unknown;\nSchema.Union([Fallback, Schema.Array(Schema.String)]);`, errors: [['shadowed', 3]] },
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
            { code: `import { Schema } from 'effect';\nclass Owner { static readonly Row = Schema.Struct({}); }\ntype Input = typeof Owner.Row.Type;\nconst read = (row: Input) => row;`, errors: [['paired', 3]] },
            { code: `import { Schema } from 'effect';\nconst Model = Schema.Struct({}).annotate({});\ntype Input = typeof Model.Type;\nconst read = (row: Input) => row;`, errors: [['paired', 3]] },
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
            `import { SqlClient } from 'effect/sql'; SqlClient.SqlClient.use((service) => { service = substitute; return service.unsafe<{ a: number }>('select 1'); });`,
        ],
        invalid: [
            { code: `import type { SqlClient } from 'effect/sql';\nconst select = (sql: SqlClient.SqlClient) => sql.unsafe<{ a: number }>('select 1');`, errors: [['asserted', 2]] },
            { code: `import { SqlClient } from 'effect/sql';\nSqlClient.SqlClient.use((service) => service.unsafe<{ a: number }>('select 1'));`, errors: [['asserted', 2]] },
            { code: `import { Effect } from 'effect'; import { SqlClient as Db } from 'effect/sql';\nEffect.gen(function* () { const client = yield* Db.SqlClient; const current = client; return current.unsafe<{ a: number }>('select 1'); });`, errors: [['asserted', 2]] },
            { code: `import type * as Sql from 'effect/sql';\nconst select = (sql: Sql.SqlClient.Base) => sql<{ a: number }>\`select 1\`;`, errors: [['asserted', 2]] },
            { code: `import { Context } from 'effect'; import { SqlClient } from 'effect/sql';\nContext.get(context, SqlClient.SqlClient).unsafe<{ a: number }>('select 1');`, errors: [['asserted', 2]] },
            { code: `import type { SqlClient } from 'effect/sql';\nconst sql: SqlClient.SqlClient = make();\nsql.unsafe<{ a: number }>('select 1');`, errors: [['asserted', 3]] },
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
        ],
        invalid: [
            { code: `type A = Readonly<{ a: string; readonly b: number }>;`, errors: [['wrapped', 1]], output: `type A = { readonly a: string; readonly b: number };` },
            { code: `type A = Readonly<{ [key: string]: string; flag?: string }>;`, errors: [['wrapped', 1]], output: `type A = { readonly [key: string]: string; readonly flag?: string };` },
            { code: `type A = Readonly</* Derived */ { a: string }>;`, errors: [['wrapped', 1]] },
        ],
    },
    'no-unchecked-type-predicate': {
        valid: [
            `const is = <K extends keyof Table>(key: K, value: unknown): value is Table[K] => test(key, value);`,
            `const is = <A>(values: readonly A[], value: unknown): value is A => values.some((item) => Object.is(item, value));`,
            `function is<A>(this: { test: (input: unknown) => input is A }, input: unknown): input is A { return this.test(input); }`,
            `const is = <A extends never>(value: unknown): value is A => false;`,
            `declare function is<A>(value: unknown): value is A;`,
        ],
        invalid: [
            { code: `const is = <A>(value: unknown): value is A => value !== null;`, errors: [['unchecked', 1]] },
            { code: `const is = <A extends { name: string }>(value: unknown): value is A => value !== null;`, errors: [['unchecked', 1]] },
            { code: `function check<A extends string>(value: unknown): asserts value is A { if (typeof value !== 'string') throw new Error(); }`, errors: [['unchecked', 1]] },
            { code: `const is = <A>(value: unknown, witness: readonly A[]): value is A => typeof value === 'string';`, errors: [['unchecked', 1]] },
            { code: `function is<A>(value: unknown, witness: readonly A[]): value is A { type Witness = typeof witness; return typeof value === 'string'; }`, errors: [['unchecked', 1]] },
        ],
    },
    'no-eval-worker': {
        valid: [
            `new Worker(new URL('./worker.ts', import.meta.url), { name: 'x' });`,
            `const open = (Worker, source) => new Worker(source, { eval: true });`,
            `const open = (URL, blob) => new SharedWorker(URL.createObjectURL(blob));`,
            `import { Worker } from 'node:worker_threads'; new Worker(path, { eval: true, ...options, eval: false });`,
        ],
        invalid: [
            { code: `import { Worker as Thread } from 'node:worker_threads'; new Thread(source, { eval: true });`, errors: [['evaluated', 1]] },
            { code: `new globalThis.SharedWorker(new URL('data:text/javascript,0'));`, errors: [['evaluated', 1]] },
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
        ],
    },
    'pure-ui-callback': {
        valid: [
            `import { Html } from 'effect/ui'; Html.component('a').make({ update: (model) => model, view: (model) => h.div(model) }); document.title;`,
            `import { Html } from 'effect/ui/html'; const Widget = { of: <A>(schema: A) => Html.component('a').make({ update: (m) => m, view: (h) => h.div() }) }; export { Widget };`,
            `import { Html, HtmlKeyboard } from 'effect/ui/html'; const KEYS = HtmlKeyboard.shortcuts([{ key: 'Escape', message: Msg.Close() }]); Html.component('a').make({ view: (h) => h.div.on('keydown', KEYS) });`,
            `import { Html, HtmlKeyboard } from 'effect/ui/html'; Html.component('a').make({ view: (h, model) => h.div.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Enter', message: Msg.Select({ id: model.id }) }])) });`,
            `import { Html, HtmlKeyboard } from 'effect/ui/html'; Html.component('a').make({ parts: (p, model) => { const active = model.id; return { root: p.part((b) => b.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Enter', message: Msg.Select({ id: active }) }]))) }; } });`,
            `import { Html, HtmlKeyboard } from 'effect/ui/html'; Html.component('a').make({ view: function (h) { return h.div.on('keydown', HtmlKeyboard.shortcuts([{ key: 'Escape', message: this.close() }])); } });`,
        ],
        invalid: [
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
        ],
    },
};

// --- [COMPOSITION] ---------------------------------------------------------------------

Object.assign(RuleTester, { describe, it });
const tester = new RuleTester({ languageOptions: { sourceType: 'module', parserOptions: { lang: 'ts' } } });
Record.toEntries(
    Record.intersection(plugin.rules, CASES, (rule, { valid, invalid }) => ({
        rule,
        valid: [...valid],
        invalid: invalid.map(({ code, errors, output = null }) => ({ code, output, errors: errors.map(([messageId, line, suggestions]) => ({ messageId, line, ...(suggestions === undefined ? {} : { suggestions }) })) })),
    })),
).forEach(([name, { rule, ...cases }]) => tester.run(name, rule, cases));

describe('rule set', () => {
    it('turns every rule of the plugin on as an error from one absolute plugin path', () => {
        expect(new Set(Record.keys(CASES))).toStrictEqual(new Set(Record.keys(plugin.rules)));
        expect(Record.keys(plugin.rules).map((name) => config.rules[`${plugin.meta.name}/${name}`])).toStrictEqual(Record.keys(plugin.rules).map(() => 'error'));
        expect(config.jsPlugins.map(isAbsolute)).toStrictEqual([true]);
    });
});
