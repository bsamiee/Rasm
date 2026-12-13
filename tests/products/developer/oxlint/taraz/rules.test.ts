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
        ],
        invalid: [
            {
                code: `import { a as b } from 'x';\nconst { left: first } = pair;\nconst c = b;\nexport { c as d };`,
                errors: [
                    ['aliased', 1],
                    ['aliased', 2],
                    ['aliased', 3],
                    ['aliased', 4],
                ],
            },
            { code: `type Requirements = Registry.Service;\ntype Own<A> = Registry.Entry;`, errors: [['aliased', 1]] },
        ],
    },
    'no-packed-binding': {
        valid: [`const [head, ...tail] = list;`, `const [a, b] = [...left, ...right];`, `const [a, b] = yield$(run);`],
        invalid: [
            { code: `const [a, b] = [1, two()] as const;`, errors: [['packed', 1]], output: `const a = 1;\nconst b = two();` },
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
    'no-immediately-invoked-function': {
        valid: [`const a = (function* () { yield 1; })();`, `run(() => 1);`],
        invalid: [{ code: `const a = (() => 1)();`, errors: [['invoked', 1]] }],
    },
    'no-imperative': {
        valid: [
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
        ],
    },
    'no-local-array-mutation': {
        valid: [
            `const register = (deps: string[]) => { deps.push('a'); }; config.configFileDependencies.push('b');`,
            `const seq = makeHostSeq(); seq.push(1); const stack = new Stack(); stack.pop();`,
            `import { Array } from 'effect'; const xs = [3, 1, 2]; const a = Array.sort(xs, order); const b = xs.toSorted(); const c = xs.toReversed();`,
        ],
        invalid: [
            {
                code: `const xs: number[] = [];\nxs.push(1);\nxs.pop();\nxs.shift();\nxs.unshift(0);\nxs.splice(0, 1);\nxs.sort();\nxs.reverse();\nxs.fill(0);\nxs.copyWithin(0, 1);\nconst ys = new Array<number>();\nys.push(2);\nconst fromArr = Array.from(src);\nfromArr.push(1);\nconst spreadArr = [...src];\nspreadArr.sort();\nconst slicedArr = src.slice();\nslicedArr.reverse();\nconst mappedArr = src.map((x) => x);\nmappedArr.push(1);`,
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
        ],
    },
    'no-lifted-condition': {
        valid: [`import { Effect, Option } from 'effect'; export const a = Effect.when(run, isReady); export const b = Option.liftPredicate(value, (each) => each > 1);`, `import { Result } from 'effect'; export const a = Result.flatMap(Result.liftPredicate(isReady, () => fallback));`],
        invalid: [
            {
                code: `import { Effect } from 'effect';\nfunction* f() {\n    yield* Effect.when(fail, Effect.succeed(a > 1));\n    yield* fail.pipe(Effect.when(Effect.succeed(b)));\n}`,
                errors: [
                    ['when', 3],
                    ['when', 4],
                ],
            },
            { code: `import { Effect } from 'effect';\nconst a = Effect.succeed(value).pipe(Effect.filterOrFail(isValid, () => invalid));`, errors: [['filter', 2]] },
            { code: `import { Option } from 'effect';\nconst a = Option.liftPredicate(value, () => ready);`, errors: [['ignored', 2]] },
            { code: `import { Option } from 'effect';\nexport const a = option.pipe(Option.filter(() => ready));`, errors: [['ignored', 2]] },
        ],
    },
    'prefer-if-statement': {
        valid: [
            `import { Array, Function, Option } from 'effect'; run(test ? act : Function.constVoid); const a = Option.map(x, act); Option.match(x, { onNone: () => skip(), onSome: act }); const run = () => Option.match(x, { onNone: () => undefined, onSome: read }); Array.match(xs, { onEmpty: () => 0, onNonEmpty: sum });`,
        ],
        invalid: [
            {
                code: `import { Array, Function, Option, UndefinedOr } from 'effect';\nOption.map(x, act);\nx.pipe(Option.filter(test), Option.tap(act));\nOption.match(x, { onNone: () => undefined, onSome: act });\nconst run = () => UndefinedOr.match(x, { onUndefined: Function.constVoid, onDefined: act });\nArray.match(xs, { onEmpty: () => {}, onNonEmpty: act });\n(test ? Function.constVoid : () => act())();`,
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
        valid: [`import { Option } from 'effect'; export const a = Option.fromUndefinedOr(x).pipe(Option.filter(test), Option.match({ onNone, onSome }));`],
        invalid: [{ code: `import { Option } from 'effect';\nconst a = Option.match(Option.fromUndefinedOr(x), { onNone, onSome });`, errors: [['wrapped', 2]] }],
    },
    'max-nested-callbacks': {
        valid: [`describe('a', () => { it('b', () => { c(() => { d(() => { e(); }); }); }); });`],
        invalid: [{ code: `a(() => { b(() => { c(() => {\n d(() => { e(); }); }); }); });`, errors: [['nested', 2]] }],
    },
    'max-params': {
        valid: [`const f = (a: A, b: B, c: C) => a; host((a, b, c, d) => a); class X extends Y { override f(a: A, b: B, c: C, d: D) {} }`],
        invalid: [{ code: `const f = (a: A, b: B, c: C, d: D) => a;`, errors: [['caller', 1]] }],
    },
    'single-export': {
        valid: [
            `export type A = string; export const b = 1;`,
            `import { Schema } from 'effect'; export class A extends Schema.Class<A>('A')({}) {} export class B extends Schema.Opaque<B>()(Schema.Struct({})) {}`,
            `import { Context, Effect, Layer } from 'effect'; class Cache extends Context.Service<Cache>()('Cache') {} const local = (input: Value) => Layer.effect(Cache)(allocate(input)).pipe(Layer.provide(dependency)); const shared = local(defaults); export { local, Cache, shared };`,
            `import { Service } from 'effect/Context'; import { succeed } from 'effect/Layer'; const Cache = Service('Cache'); export { Cache }; export const offline = succeed(Cache, storage);`,
            `import { Context, Layer } from 'effect'; import { scopedCache } from './host'; export class Cache extends Context.Service<Cache>()('Cache') {} export const cached = (): Layer.Layer<Cache> => scopedCache(Cache);`,
            `import { Context, Effect, Layer } from 'effect'; const Cache = Context.Service('Cache'); const shared = Effect.fnUntraced(function* () { const store = yield* allocate; return Context.make(Other, other).pipe(Context.add(Cache, store)); }, Layer.effectContext); export { Cache, shared };`,
            `import { Context, Effect, Layer } from 'effect'; const Cache = Context.Service('Cache'); const setup = Cache.pipe(Effect.andThen(open), Layer.effectDiscard, Layer.provide(dependency)); export { Cache, setup };`,
            `import { Context, Effect, Layer } from 'effect'; export const Host = Context.Service('Host'); const report = Effect.tapCauseIf(canReport, Effect.logError); export const connection = Effect.gen(function* () { const host = yield* Host; yield* open(host); }).pipe(report, Effect.forkScoped, Layer.effectDiscard);`,
            `import { Context, Effect, Layer } from 'effect'; import { McpServer } from 'effect/ai'; const Server = Context.Service('Server'); const options = Effect.fnUntraced(function* () { yield* app.pipe(Layer.provideMerge(Layer.succeed(Server, handlers)), Layer.build); return metadata; }); export { Server }; export const stdio = options().pipe(Effect.map(McpServer.layerStdio), Layer.unwrap);`,
            `import { Context, Layer } from 'effect'; import { BrowserHost } from 'effect/ui/html'; export class Overlay extends Context.Service<Overlay>()('Overlay') { static readonly Host = component; } export const page = Layer.mergeAll(BrowserHost.defineElement(tag, Overlay.Host, config), mount);`,
        ],
        invalid: [
            { code: `const a = 1;\nexport const b = 2;\nexport { a };`, errors: [['second', 3]] },
            { code: `import { Context, Layer } from 'effect'; export const Cache = Context.Service('Cache'); const Other = Context.Service('Other');\nexport const other = Layer.succeed(Other, {} as typeof Cache.Service);`, errors: [['second', 2]] },
            { code: `import { Context, Layer } from 'effect'; export const Cache = Context.Service('Cache');\nexport const other = (Cache: Key) => Layer.succeed(Cache, store);`, errors: [['second', 2]] },
            { code: `import { Context, Layer } from 'effect'; export const Cache = Context.Service('Cache');\nexport const other = (Layer: Api) => Layer.succeed(Cache, store);`, errors: [['second', 2]] },
            { code: `import { Context } from 'effect'; import { Layer } from 'another-kit'; export class Cache extends Context.Service<Cache>()('Cache') {}\nexport const other = (): Layer.Layer<Cache> => differentApi();`, errors: [['second', 2]] },
            { code: `import { Context, Layer } from 'effect'; export const Cache = Context.Service('Cache');\nexport const other = Layer.provide(Layer.effect(Other, impl), Layer.succeed(Cache, store));`, errors: [['second', 2]] },
            { code: `import { Context, Layer } from 'effect'; export const Cache = Context.Service('Cache');\nexport function scoped(fork: boolean) { if (fork) return Layer.succeed(Cache, cache); return Layer.succeed(Other, other); }`, errors: [['second', 2]] },
            {
                code: `import { Context, Effect, Layer } from 'effect'; import { McpServer } from 'effect/ai'; export const Server = Context.Service('Server'); const prepare = Effect.fnUntraced(function* () { const unbuilt = Layer.succeed(Server, handlers); return metadata; });\nexport const stdio = prepare().pipe(Effect.map(McpServer.layerStdio), Layer.unwrap);`,
                errors: [['second', 2]],
            },
        ],
    },
    'no-reexport': {
        valid: [`import { a } from 'x'; const b = a(); export { b };`],
        invalid: [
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
        ],
        invalid: [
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
    'no-run-outside-program': {
        valid: [`import { NodeRuntime } from '@effect/platform-node'; NodeRuntime.runMain(program);`, `import { NodeRuntime } from '@effect/platform-node'; export const a = 1; if (import.meta.main) { NodeRuntime.runMain(a); }`],
        invalid: [
            { code: `import { NodeRuntime } from '@effect/platform-node';\nexport const start = () => NodeRuntime.runMain(program);`, errors: [['outside', 2]] },
            { code: `import { NodeRuntime } from '@effect/platform-node';\nexport const a = 1;\nNodeRuntime.runMain(a);`, errors: [['outside', 3]] },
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
        valid: [`import { Effect } from 'effect'; Effect.fn('a')(function* () {}, Effect.scoped);`],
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
        ],
    },
    'error-class-name': {
        valid: [`import { Schema } from 'effect'; class ReadError extends Schema.TaggedError<ReadError>()('ReadError', {}) {}`],
        invalid: [{ code: `import { Schema } from 'effect';\nclass Missing extends Schema.TaggedError<Missing>()('Missing', {}) {}`, errors: [['suffix', 2]] }],
    },
    'no-catch-all-before-union-member': {
        valid: [`import { Schema } from 'effect'; Schema.Union([Schema.String, Schema.Unknown]);`],
        invalid: [{ code: `import { Schema } from 'effect';\nSchema.Union([Schema.Unknown, Schema.String]);`, errors: [['shadowed', 2]] }],
    },
    'no-function-scoped-constant': {
        valid: [
            `import { Schema } from 'effect'; const of = <A>(item: A) => Schema.Struct({ item }); const Tree = Schema.Struct({ next: Schema.suspend(() => Schema.Array(Tree)) }); const Derived = Tree.mapFields((fields) => ({ ...fields, at: Schema.Array(Schema.String) }));`,
            `import { Schema } from 'effect'; export const placed = <F extends Schema.Struct.Fields>(fields: F) => Schema.Struct({ ...fields, asset: Schema.String }).pipe(Schema.encodeKeys({ asset: 'assetId' }));`,
            `import { pipe, Schema } from 'effect'; export const wire = (cause: typeof Schema.String) => pipe(Schema.Unknown, Schema.decodeTo(Schema.Struct({ cause })), Schema.decodeTo(Schema.Unknown));`,
            `import { Schema } from 'effect'; export const encode = (schema: typeof Schema.Int) => Schema.encodeTo(Schema.Number)(schema);`,
        ],
        invalid: [
            { code: `import { Schema } from 'effect';\nconst read = (raw) => {\nconst Row = Schema.Struct({ rows: Schema.Array(Schema.String) });\nreturn Row; };`, errors: [['rebuilt', 3]] },
            {
                code: `import { pipe, Schema } from 'effect';\nconst Row = Schema.Struct({ asset: Schema.String });\nexport const encode = (later) => pipe(Row, Schema.encodeKeys({ asset: 'assetId' }), later);`,
                errors: [['rebuilt', 3]],
            },
            { code: `import { pipe, Schema } from 'effect';\nexport const read = (raw) => pipe(raw, Schema.decodeUnknownSync(Schema.String));`, errors: [['rebuilt', 2]] },
            { code: `import { Schema } from 'effect';\nexport const encode = () => Schema.encodeTo(Schema.Number)(Schema.Int);`, errors: [['rebuilt', 2]] },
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
            `import { Schema } from 'other'; class Row extends Schema.Opaque<Row>()(Schema.Struct({})) {} export class Owner { static readonly Row = Row; }`,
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
        ],
    },
    'no-asserted-row-type': {
        valid: [`sql.unsafe('select 1');`],
        invalid: [{ code: `sql.unsafe<{ a: number }>('select 1');`, errors: [['asserted', 1]] }],
    },
    'no-readonly-wrapper': {
        valid: [`type A = Readonly<Record<string, number>>;`],
        invalid: [{ code: `type A = Readonly<{ a: string; readonly b: number }>;`, errors: [['wrapped', 1]], output: `type A = { readonly a: string; readonly b: number };` }],
    },
    'no-unchecked-type-predicate': {
        valid: [`const is = <K extends keyof Table>(key: K, value: unknown): value is Table[K] => test(key, value);`],
        invalid: [{ code: `const is = <A>(value: unknown): value is A => value !== null;`, errors: [['unchecked', 1]] }],
    },
    'no-eval-worker': {
        valid: [`new Worker(new URL('./worker.ts', import.meta.url), { name: 'x' });`],
        invalid: [{ code: `new Worker(source, { eval: true });`, errors: [['evaluated', 1]] }],
    },
    'no-render-intl-allocation': {
        valid: [
            `import { Html } from 'effect/ui/html'; const fmt = new Intl.NumberFormat('en'); Html.component('a').make({ update: (m) => m, view: (h, m) => h.span(fmt.format(m)) });`,
            `import { Html } from 'effect/ui/html'; const cache = new Map(); Html.component('a').make({ update: (m) => m, view: (h) => cache.getOrInsertComputed(h.props.locale, (tag) => new Intl.Segmenter(tag)) });`,
            `import { Function } from 'effect'; import { Html } from 'effect/ui/html'; Html.component('a').make({ update: (m) => m, view: (h) => Function.memoize((opts: Intl.NumberFormatOptions) => new Intl.NumberFormat('en', opts))(h.props.opts) });`,
            `import { Html } from 'effect/ui/html'; Html.component('a').make({ init: () => new Intl.NumberFormat('en'), update: (m) => m, view: (h) => h.div() });`,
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
        ],
    },
    'no-undetached-listener': {
        valid: [`const a = () => { process.on('exit', stop); return () => process.off('exit', stop); }; const b = (signal) => { window.addEventListener('x', run, { signal }); }; process.on('exit', stop);`],
        invalid: [
            {
                code: `const a = () => {\nprocess.on('exit', stop); };\nemitter.off('x', () => stop());`,
                errors: [
                    ['attached', 2],
                    ['unmatched', 3],
                ],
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
        expect(Record.keys(plugin.rules).map((name) => config.rules[`${plugin.meta.name}/${name}`])).toStrictEqual(Record.keys(plugin.rules).map(() => 'error'));
        expect(config.jsPlugins.map(isAbsolute)).toStrictEqual([true]);
    });
});
