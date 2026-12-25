import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-discarded-branch', {
    valid: [
        { name: 'accepts a projection whose result is kept', code: `import { Function, Option } from 'effect'; const kept = Option.map(x, Function.identity);` },
        { name: 'accepts a match whose arms return values to a caller', code: `import { Function, Option } from 'effect'; const run = () => Option.match(x, { onNone: () => undefined, onSome: Function.identity });` },
        { name: 'allows match returning constVoid when its return value is consumed', code: `import { Function, Option } from 'effect'; const result = Option.match(x, { onNone: Function.constVoid, onSome: length }); consume(result);` },
        { name: 'accepts an Option.match arm that calls a function', code: `import { Option } from 'effect'; Option.match(x, { onNone: () => skip(), onSome: act });` },
        { name: 'accepts an Array.match arm held outside the module', code: `import { Array } from 'effect'; Array.match(xs, { onEmpty: () => 0, onNonEmpty: sum });` },
        { name: 'accepts an UndefinedOr.match arm held outside the module', code: `import { Function, UndefinedOr } from 'effect'; UndefinedOr.match(value, { onUndefined: Function.constVoid, onDefined: act });` },
        { name: 'accepts Option.map over a function held outside the module', code: `import { Option } from 'effect'; Option.map(value, act);` },
        { name: 'accepts handlers held in an object', code: `import { Array, Function } from 'effect'; const choices = { onNone: Function.constVoid, onEmpty: initialize, onNonEmpty: read }; Array.match(items, choices);` },
        { name: 'allows Array.match with spread handlers whose arms cannot be proved pure', code: `import { Array, Function } from 'effect'; Array.match(items, { onEmpty: Function.constVoid, ...handlers });` },
        { name: 'allows Array.map building effects passed to Effect.all', code: `import { Array, Effect } from 'effect'; const tasks = Array.map(inputs, (id) => Effect.sync(() => write(id))); Effect.all(tasks);` },
        { name: 'allows yielding an Effect returned by Option.match', code: `import { Effect, Option } from 'effect'; function* run() { yield* Option.match(x, { onNone: () => Effect.void, onSome: Effect.succeed }); }` },
    ],
    invalid: [
        { name: 'reports discarded Option.map with Function.identity', code: `import { Function, Option } from 'effect';\nOption.map(x, Function.identity);`, errors: [{ messageId: 'value', line: 2 }] },
        { name: 'reports discarded Array.match with pure arms', code: `import { Array, Function } from 'effect';\nArray.match(xs, { onEmpty: () => false, onNonEmpty: Function.identity });`, errors: [{ messageId: 'value', line: 2 }] },
        { name: 'reports pure Option.map discarded via void sequence and satisfies', code: `import { Function, Option } from 'effect';\nvoid (audit(), Option.map(value, Function.identity) satisfies Option.Option<number>);`, errors: [{ messageId: 'value', line: 2 }] },
        { name: 'reports discarded Option.match whose onSome arm builds a lazy Effect', code: `import { Effect, Option } from 'effect';\nOption.match(x, { onNone: () => undefined, onSome: () => Effect.sync(act) });`, errors: [{ messageId: 'effect', line: 2 }] },
    ],
});

testRule('no-immediately-invoked-function', {
    valid: [
        { name: 'ignores a generator', code: `const a = (function* () { yield 1; })();` },
        { name: 'ignores an async function', code: `const response = (async () => await fetch(url))();` },
        { name: 'allows functions passed as arguments rather than invoked immediately', code: `run(() => 1);` },
        { name: 'accepts a block that disposes a resource', code: `const result = (() => { using file = open(); return read(file); })();` },
        { name: 'accepts a block that returns early', code: `const selected = (() => { if (done) return saved; return load(); })();` },
        { name: 'accepts a function that binds this', code: `const apply = (function () { return this.value; }).call(record);` },
        { name: 'accepts a function that reads arguments', code: `const args = (function () { return Array.from(arguments); })(1, 2);` },
        { name: 'accepts a block behind a condition', code: `const result = ready && (() => { const file = open(); return read(file); })();` },
        { name: 'accepts a block nested in an argument', code: `const schema = { get name() { return run((() => { const text = read(); return clean(text); })()); } };` },
    ],
    invalid: [
        { name: 'fixes a zero-parameter expression arrow IIFE to its body', code: `const a = (() => 1)();`, output: `const a = 1;`, errors: [{ messageId: 'invoked', line: 1 }] },
        { name: 'reports a statement-position block IIFE without autofixing multi-step statements', code: `const a = (() => { const file = open(); return read(file); })();`, errors: [{ messageId: 'invoked', line: 1 }] },
    ],
});

testRule(
    'no-imperative',
    {
        valid: [
            { name: 'accepts a counted loop that calls a parameter', code: `function sample(run, count) { for (let i = 1; i < count; i += 1) { run(); } return run(); }` },
            { name: 'accepts a counted loop that awaits a parameter', code: `async function measure(work, n) { for (let j = 0; j < n; j++) { await work(); } }` },
            { name: 'accepts statements of a function a compiler translates to a shader', code: `const noise = tgpu.fn([d.vec2f], d.f32)((p) => { 'use gpu'; let sum = d.f32(0); for (let i = 0; i < 4; i += 1) { sum += hash(p); if (sum > 1) { break; } } if (sum > p.x) { return p.x; } return sum; });` },
            { name: 'accepts statements of a function nested in a translated one', code: `const run = () => { 'use gpu'; const step = () => { let sum = 0; return sum; }; return step(); };` },
            { name: 'accepts statements under a directive the options name', code: `const kernel = (n) => { 'use wasm'; let sum = 0; return sum; };`, options: [{ directives: ['use wasm'] }] },
            { name: 'accepts one if at module level', code: `if (ready) { start(); }` },
            { name: 'allows a single host guard if inside an Oxlint rule visitor', code: `import { defineRule } from '@oxlint/plugins'; export const rule = defineRule({ create: (context) => ({ IfStatement: (node) => { if (node.alternate !== null) { context.report({ node }); } } }) });` },
            { name: 'allows a single host guard if inside a Symbol.dispose protocol method', code: `export class Scope extends Base { [Symbol.dispose]() { if (this.open) { this.close(); } } }` },
            { name: 'accepts one if in an inline listener', code: `element.addEventListener('keydown', ({ key }) => { if (key === 'Escape') { hide(); } });` },
            { name: 'accepts one if in a listener bound to a constant', code: `const onKeyUp = (event: KeyboardEvent): void => { if (event.key === 'Alt') { event.preventDefault(); } }; addEventListener('keyup', onKeyUp); removeEventListener('keyup', onKeyUp);` },
            { name: 'accepts one if in a callback of a host', code: `input.onEvery((item) => { if (item.ok) { report(item); } });` },
            { name: 'accepts one if in a forEach callback of a host object', code: `host.forEach((item) => { if (item.ok) { report(item); } });` },
            { name: 'accepts one if in a method typed as void', code: `export const Api = {\nwrite: (key: string): void => {\nif (key !== '') { store(key); }\n},\n};` },
            { name: 'accepts one if in an Effect.sync thunk', code: `import { Effect } from 'effect'; export const g = Effect.sync(() => { if (ready) { start(); } });` },
            { name: 'accepts one if that completes a Deferred from a host callback', code: `import { Deferred, Effect } from 'effect'; register({ onAdd: () => { if (ready()) { Deferred.doneUnsafe(opened, Effect.void); } } });` },
            { name: 'accepts one if that offers to a Queue from a listener', code: `import { offerUnsafe } from 'effect/Queue'; element.addEventListener('message', (event) => { if (wanted(event)) { offerUnsafe(queue, event); } });` },
            { name: 'allows top-level import.meta.main entrypoint guard', code: `import { Effect } from 'effect'; import { NodeRuntime } from '@effect/platform-node/NodeRuntime'; export const io = 1; if (import.meta.main) { NodeRuntime.runMain(Effect.gen(function* () { return yield* Effect.succeed(io); })); }` },
            { name: 'accepts a sole throw outside Effect code', code: `export const check = (x: number) => { if (x > 1) { throw new RangeError('limit'); } return x; };` },
        ],
        invalid: [
            { name: 'reports mutable let declarations outside loop headers', code: `let a = 1;`, errors: [{ messageId: 'binding', line: 1 }] },
            { name: 'reports a function beside a translated one', code: `const shade = () => { 'use gpu'; let sum = 0; return sum; };\nconst total = () => { let sum = 0; return sum; };`, errors: [{ messageId: 'binding', line: 2 }] },
            { name: 'reports a function under a directive of JavaScript', code: `const total = () => { 'use strict'; let sum = 0; return sum; };`, errors: [{ messageId: 'binding', line: 1 }] },
            { name: 'reports a function whose text names the directive after a step', code: `const total = () => { start(); 'use gpu'; let sum = 0; return sum; };`, errors: [{ messageId: 'binding', line: 1 }] },
            {
                name: 'reports for-of and while loops',
                code: `for (const b of c) d(b);\nwhile (e) f();`,
                errors: [
                    { messageId: 'loop', line: 1 },
                    { messageId: 'loop', line: 2 },
                ],
            },
            { name: 'reports indexed for loop passing an element argument', code: `function visit(run, values) { for (let i = 0; i < values.length; i++) { run(values[i]); } }`, errors: [{ messageId: 'loop', line: 1 }] },
            {
                name: 'reports counted for loop with multiple statements or non-parameter callee',
                code: `function drain(run, n) { for (let i = 0; i < n; i++) { run(); clear(); } }\nfunction poll(n) { for (let i = 0; i < n; i++) { fetch(); } }`,
                errors: [
                    { messageId: 'loop', line: 1 },
                    { messageId: 'loop', line: 2 },
                ],
            },
            { name: 'reports chained if-else-if in host procedure position once on the head if', code: `if (a) { b(); } else if (c) { d(); }`, errors: [{ messageId: 'host', line: 1 }] },
            { name: 'reports early return guard inside a host listener callback', code: `element.addEventListener('click', () => {\nif (busy) { return; }\nrun();\n});`, errors: [{ messageId: 'host', line: 2 }] },
            { name: 'fixes value-returning if followed by return into a ternary', code: `export const f = (x: number) => {\nif (x > 1) { return 1; }\nreturn 2;\n};`, output: `export const f = (x: number) => {\nreturn x > 1 ? 1 : 2;\n};`, errors: [{ messageId: 'value', line: 2 }] },
            {
                name: 'fixes an if whose values hold a comment and leaves one whose comment has no place in a ternary',
                code: `export const f = (x: number) => {\nif (x > 1) { return 1; }\nreturn size(/* em */ 2);\n};\nexport const g = (x: number) => {\nif (x > 1) { return 1; }\n// fallback\nreturn 2;\n};`,
                output: `export const f = (x: number) => {\nreturn x > 1 ? 1 : size(/* em */ 2);\n};\nexport const g = (x: number) => {\nif (x > 1) { return 1; }\n// fallback\nreturn 2;\n};`,
                errors: [
                    { messageId: 'value', line: 2 },
                    { messageId: 'value', line: 6 },
                ],
            },
            {
                name: 'classifies value-returning if testing Deferred.isDoneUnsafe as value rather than effect',
                code: `import { Deferred } from 'effect';\nexport const choose = () => { if (Deferred.isDoneUnsafe(ready)) { return 'ready'; } return 'waiting'; };`,
                output: `import { Deferred } from 'effect';\nexport const choose = () => { return Deferred.isDoneUnsafe(ready) ? 'ready' : 'waiting'; };`,
                errors: [{ messageId: 'value', line: 2 }],
            },
            { name: 'reports switch returning literal branches as value', code: `const choose = (kind: 'file' | 'directory') => {\nswitch (kind) { case 'file': return 'open'; default: return 'walk'; }\n};`, errors: [{ messageId: 'value', line: 2 }] },
            {
                name: 'reports early return yield* inside Effect.fnUntraced without autofixing when no trailing return follows',
                code: `import { Effect } from 'effect';\nexport const f = Effect.fnUntraced(function* (dryRun: boolean) {\nif (dryRun) { return yield* Effect.log('dry'); }\nyield* write;\n});`,
                errors: [{ messageId: 'effect', line: 3 }],
            },
            {
                name: 'fixes conditional yield* inside Effect.fnUntraced to yield* ternary with Effect.void',
                code: `import { Effect } from 'effect';\nexport const f = Effect.fnUntraced(function* (changed: boolean) {\nif (changed) { yield* write; }\n});`,
                output: `import { Effect } from 'effect';\nexport const f = Effect.fnUntraced(function* (changed: boolean) {\nyield* changed ? write : Effect.void;\n});`,
                errors: [{ messageId: 'effect', line: 3 }],
            },
            { name: 'reports import.meta.main guard when it adds an else branch', code: `import { Effect } from 'effect';\nif (import.meta.main) { run(Effect.succeed(1)); } else { load(); }`, errors: [{ messageId: 'effect', line: 2 }] },
            { name: 'reports non-Unsafe Effect carrier call inside a host callback as effect', code: `import { Deferred } from 'effect';\nregister({ onAdd: () => { if (ready()) { run(Deferred.succeed(opened, true)); } } });`, errors: [{ messageId: 'effect', line: 2 }] },
            { name: 'reports if inside typed array forEach callback as traversal', code: `const visit = (items: readonly Item[]) => items.forEach((item) => {\nif (item.ok) { report(item); }\n});`, errors: [{ messageId: 'traversal', line: 2 }] },
            { name: 'reports if inside Effect Array.forEach callback as traversal', code: `import { Array } from 'effect';\nArray.forEach(items, (item) => {\nif (item.ok) { report(item); }\n});`, errors: [{ messageId: 'traversal', line: 3 }] },
            { name: 'reports a sole throw in Effect code', code: `import { Effect } from 'effect';\nexport const check = (x: number) => {\nif (x > 1) { throw new RangeError('limit'); }\nreturn Effect.succeed(x);\n};`, errors: [{ messageId: 'value', line: 3 }] },
            { name: 'reports a throw after another step outside Effect code', code: `export const check = (x: number) => {\nif (x > 1) { log(x); throw new RangeError('limit'); }\nreturn x;\n};`, errors: [{ messageId: 'value', line: 2 }] },
            { name: 'reports a counted loop that collects awaited results', code: `async function gather(read, n) { for (let i = 0; i < n; i++) { results.push(await read()); } }`, errors: [{ messageId: 'loop', line: 1 }] },
            { name: 'reports a counted loop to a literal bound', code: `function sample(run) { for (let i = 0; i < 3; i++) { run(); } }`, errors: [{ messageId: 'loop', line: 1 }] },
        ],
    },
    { everywhere: true },
);

testRule('no-local-array-mutation', {
    valid: [
        { name: 'ignores a parameter', code: `const register = (deps: string[]) => { deps.push('a'); };` },
        { name: 'accepts a slot written in a function a compiler translates to a shader', code: `const table = () => { 'use gpu'; const xs = [1, 2]; xs[0] = 3; return xs; };` },
        { name: 'ignores an array held by another object', code: `config.configFileDependencies.push('b');` },
        { name: 'ignores a push method of a called result', code: `const seq = makeHostSeq(); seq.push(1);` },
        { name: 'ignores a pop method of another class', code: `const stack = new Stack(); stack.pop();` },
        { name: 'accepts push without a value', code: `const xs: number[] = []; xs.push();` },
        { name: 'accepts unshift without a value', code: `const xs: number[] = []; xs.unshift();` },
        { name: 'accepts Array.sort', code: `import { Array } from 'effect'; const xs = [3, 1, 2]; const a = Array.sort(xs, order);` },
        { name: 'accepts toSorted', code: `const xs = [3, 1, 2]; const b = xs.toSorted();` },
        { name: 'ignores a mapped Option', code: `import { Option } from 'effect'; const mapped = Option.map(input, (x) => x); mapped.push(1);` },
        { name: 'ignores a map of an untyped parameter', code: `const open = (source) => { const b = source.map(f); b.push(1); };` },
        { name: 'ignores a slice of an unknown value', code: `const nativeSlice = text.slice(0); nativeSlice.fill(0);` },
        { name: 'ignores a constant initialized from itself', code: `const cycle = (cycle).map(f); cycle.push(1);` },
        { name: 'ignores Array.fromIterable, which can return its input', code: `import { Array } from 'effect'; const xs = Array.fromIterable(external); xs.reverse();` },
        { name: 'ignores a write under a computed key', code: `const data = [1, 2]; data[metadata] = marker;` },
        { name: 'ignores an element read as a destructuring key', code: `const data = [1, 2]; ({ [data[0]]: entry.value } = values);` },
        { name: 'allows mutating a reducer accumulator that was reassigned to an external array', code: `const rows = [1].reduce((out, n) => { out = external; out.push(n); return out; }, []);` },
    ],
    invalid: [
        {
            name: 'reports mutating arrays built via new Array, Array.from, spread, slice, and Effect Array.copy',
            code: `import { Array as EffectArray } from 'effect';\nconst ys = new Array<number>();\nys.push(2);\nconst fromArr = Array.from(src);\nfromArr.push(1);\nconst spreadArr = [...src];\nspreadArr.sort();\nconst slicedArr = spreadArr.slice();\nslicedArr.reverse();\nconst copy = EffectArray.copy(src);\ncopy.reverse();`,
            errors: [
                { messageId: 'mutation', line: 3 },
                { messageId: 'mutation', line: 5 },
                { messageId: 'mutation', line: 7 },
                { messageId: 'mutation', line: 9 },
                { messageId: 'mutation', line: 11 },
            ],
        },
        { name: 'reports mutating a local array derived by mapping a readonly array parameter', code: `export const use = (items: readonly number[]) => { const copy = items.map(f); copy.reverse(); };`, errors: [{ messageId: 'mutation', line: 1 }] },
        { name: 'reports mutating a local array via computed mutator method name', code: `const rows = Array.from(values);\nconst append = 'push'; rows[append](5);`, errors: [{ messageId: 'mutation', line: 2 }] },
        { name: 'reports mutating an array-literal seed accumulator inside reduce', code: `const rows = [1].reduce((out, n) => {\nout.push(n);\nreturn out;\n}, []);`, errors: [{ messageId: 'mutation', line: 2 }] },
        {
            name: 'reports indexed slot updates and length truncation on a local array',
            code: `const rows = [0];\nconst index = 0; rows[index]++;\nrows.length = 0;`,
            errors: [
                { messageId: 'indexed', line: 2 },
                { messageId: 'indexed', line: 3 },
            ],
        },
        { name: 'reports destructuring assignments targeting local array slots', code: `const rows = [1, 2];\n[rows[0], { content: rows[1] }] = [9, { content: 8 }];`, errors: [{ messageId: 'indexed', line: 2 }] },
        {
            name: 'reports each method that mutates an array literal',
            code: `const xs: number[] = [];\nxs.push(1);\nxs.pop();\nxs.shift();\nxs.unshift(0);\nxs.splice(0, 1);\nxs.sort();\nxs.reverse();\nxs.fill(0);\nxs.copyWithin(0, 1);`,
            errors: [
                { messageId: 'mutation', line: 2 },
                { messageId: 'mutation', line: 3 },
                { messageId: 'mutation', line: 4 },
                { messageId: 'mutation', line: 5 },
                { messageId: 'mutation', line: 6 },
                { messageId: 'mutation', line: 7 },
                { messageId: 'mutation', line: 8 },
                { messageId: 'mutation', line: 9 },
                { messageId: 'mutation', line: 10 },
            ],
        },
        { name: 'reports a mutation of a mapped Array.from of globalThis', code: `const mapped = globalThis.Array.from(src).map((x) => x);\nmapped.push(1);`, errors: [{ messageId: 'mutation', line: 2 }] },
    ],
});
