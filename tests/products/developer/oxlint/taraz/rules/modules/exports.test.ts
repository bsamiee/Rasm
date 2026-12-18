import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-forwarded-member', {
    valid: [
        { name: 'accepts a helper that reads an inherited protected field', code: `class Base { protected name = ''; } export class Sample extends Base { static parse() { return new Sample(); } static nameOf() { return Sample.parse().name; } }` },
        { name: 'accepts a helper over a factory of unknown type', code: `export class Sample { static parse(input: string) { return read(input); } static nameOf(input: string) { return Sample.parse(input).name; } }` },
        { name: 'accepts a helper that reads a protected parameter field', code: `export class Sample { constructor(protected readonly name: string) {} static parse(input: string) { return new Sample(input); } static nameOf(input: string) { return Sample.parse(input).name; } }` },
        { name: 'accepts a helper with a decorated parameter', code: `export class Sample { static parse(input: string) { return { name: input }; } static nameOf(@Inject() input: string) { return Sample.parse(input).name; } }` },
        { name: 'accepts a helper over a private factory', code: `export class Sample { private static parse(input: string) { return { name: input }; } static nameOf(input: string) { return Sample.parse(input).name; } }` },
        { name: 'accepts a helper that changes its argument', code: `export class Sample { static parse(input: string) { return { name: input }; } static nameOf(input: string) { return Sample.parse(input.trim()).name; } }` },
        { name: 'ignores a parameter that shadows the class', code: `export class Sample { static parse(input: string) { return { name: input }; } static nameOf(Sample: Source) { return Sample.parse(Sample).name; } }` },
        { name: 'accepts an async helper', code: `export class Sample { static parse(input: string) { return { name: input }; } static async nameOf(input: string) { return Sample.parse(input).name; } }` },
        { name: 'accepts a helper that reads a private field', code: `export class Sample { private readonly name = ''; static parse(input: string) { return new Sample(input); } static nameOf(input: string) { return Sample.parse(input).name; } }` },
        { name: 'accepts an overloaded helper', code: `export class Sample { static parse(input: string) { return { name: input }; } static nameOf(input: string): string; static nameOf(input: string) { return Sample.parse(input).name; } }` },
        { name: 'accepts an instance field that holds a local function', code: `const read = (code: number) => code + 2; export class Decoder { readonly read = read; }` },
        { name: 'accepts a getter that returns its own object', code: `export const Reflector = { get self() { return Reflector; } };` },
        { name: 'accepts a namespace that declares its member', code: `export namespace State { export const read = () => 1; }` },
        { name: 'accepts a member of a local object', code: `const receiver = { read: () => 1 }; export const entry = { read: receiver.read };` },
        { name: 'accepts a member of a class exported as a type', code: `class Device { static read() { return 1; } } export type { Device }; export const driver = { read: Device.read };` },
        { name: 'accepts enum members under other keys', code: `import { FillRule } from 'clipper2-ts'; export const Polygon = { fillRule: { nonzero: FillRule.NonZero, evenodd: FillRule.EvenOdd } as const satisfies Record<FillMode, FillRule> };` },
        { name: 'accepts a member renamed beside a new one', code: `import { Span } from 'text'; export const Kerning = { units: Span.graphemes, calibrate: (face) => calibrate(face) };` },
        { name: 'accepts a static getter that reads a protected static of a local class', code: `class Device { protected static inputChannels = 4; } export class Transform extends Device { static get channels() { return Device.inputChannels; } }` },
        { name: 'accepts a static getter that reads a protected static of an exported class', code: `export class Device { protected static inputChannels = 4; } export class Transform extends Device { static get inputChannels() { return Device.inputChannels; } }` },
        { name: 'accepts a member read through an optional chain', code: `import { host } from 'sdk'; export const X = { read: host?.read };` },
        { name: 'accepts a recursive local function', code: `const a = (n: number): number => (n > 0 ? a(n - 1) : 0); const X = { a, b: Owner.b } as const; export { X };` },
        { name: 'accepts a local value read twice', code: `const a = 1; const X = { a, twice: a * 2 } as const; export { X };` },
        { name: 'accepts values unpacked from one call', code: `const { A, B } = make(); const c: Set<number> = new Set(); const X = { A, B, c }; export { X };` },
        { name: 'accepts a getter over a private name', code: `export class Transform { readonly #device = open(); get inputChannels() { return this.#device.inputChannels; } }` },
        { name: 'accepts a getter paired with a setter in a class', code: `export class Transform { readonly device = open(); get channels() { return this.device.inputChannels; } set channels(value: number) { this.device.configure(value); } }` },
        { name: 'accepts a getter paired with a setter in an object', code: `export const Transform = { device: open(), set channels(value: number) { this.device.configure(value); }, get channels() { return this.device.inputChannels; } };` },
        { name: 'accepts a getter whose source a later field replaces', code: `const initial = { device: open(1), get channels() { return this.device.inputChannels; } }; export const Transform = { ...initial, device: open(2) };` },
        { name: 'accepts getters over private and protected fields', code: `export class Transform { private readonly input = open(); protected readonly output = open(); get inputChannels() { return this.input.inputChannels; } get outputChannels() { return this.output.outputChannels; } }` },
        { name: 'accepts a getter over a private parameter field', code: `export class Transform { constructor(private readonly device: Device) {} get inputChannels() { return this.device.inputChannels; } }` },
        { name: 'accepts a member of a held call result', code: `const owner = open(); export const facade = { inputChannels: owner.inputChannels };` },
        { name: 'accepts a local value computed before another statement', code: `const inputChannels = readChannels(); updateProfile(); export const transform = { inputChannels };` },
        { name: 'accepts a local value computed before an earlier field', code: `const inputChannels = readChannels(); export const transform = { profile: updateProfile(), inputChannels };` },
        { name: 'accepts a getter over a local value', code: `const inputChannels = readChannels(); export class Transform { get inputChannels() { return inputChannels; } }` },
        { name: 'accepts a local value whose type satisfies narrows', code: `declare function mode<T extends 'read' | 'write' = 'read'>(): T; const access = mode(); export const X = { access } satisfies { access: 'read' | 'write' };` },
        { name: 'accepts a method written by shorthand as __proto__', code: `const __proto__ = () => 0; export const X = { __proto__ };` },
        { name: 'accepts a copied member a later source replaces', code: `import { read } from 'io'; export const X = Object.assign({}, { read }, { read: () => read(defaults) });` },
        { name: 'accepts an entry a later entry replaces', code: `import { read } from 'io'; export const X = Object.fromEntries([['read', read], ['read', () => read(defaults)]]);` },
        { name: 'accepts entries a later spread can replace', code: `import { read } from 'io'; export const X = Object.fromEntries([['read', read], ...overrides]);` },
        { name: 'accepts a copy assigned through a setter', code: `import { read } from 'io'; export const X = Object.assign({ set read(operation) { register(operation); } }, { read });` },
        { name: 'accepts a private static that holds an import', code: `import { read } from 'io'; export class X { private static options = { read }; }` },
        { name: 'accepts a member a later spread can replace', code: `import { read } from 'io'; export const X = { read, ...overrides };` },
        { name: 'accepts a getter that wraps its import beside a setter', code: `import { read } from 'io'; export const X = { set read(path: string) { use(path); }, get read() { return wrap(read); } };` },
        { name: 'allows shadowed Object.assign on an exported object', code: `import { read } from 'io'; const Object = { assign: (target, defaults, handler) => handler() }; export const X = Object.assign({}, { read }, build);` },
    ],
    invalid: [
        {
            name: 'reports static class methods forwarding a public field, Data.Class field, or method of their own factory',
            code: `import { Data } from 'effect';\nclass Sample { static parse(input: string) { return { name: input }; }\nstatic nameOf(input: string) { return Sample.parse(input).name; } } export { Sample };\nexport class RecordSample extends Data.Class<{ readonly value: string }> { static parse(input: string): RecordSample { return cached(input); }\nstatic valueOf(input: string) { return RecordSample.parse(input).value; } }\nexport class TreeSample { static parse(input: string) { return new TreeSample(input); } at(n: number) { return this.nodes[n]; }\nstatic at(input: string, n: number) { return TreeSample.parse(input).at(n); } }`,
            errors: [
                { messageId: 'forwarded', line: 3 },
                { messageId: 'forwarded', line: 5 },
                { messageId: 'forwarded', line: 7 },
            ],
        },
        {
            name: 'reports imported members forwarded through object literals, class fields, Object.fromEntries, and Object.freeze',
            code: `import { read } from 'io';\nconst key = 'extra';\nexport const A = { read, [key]: 1 };\nexport class B { readonly read = read; }\nexport const C = Object.fromEntries([['read', read]]);\nexport const D = Object.freeze({ ...{ read } });`,
            errors: [
                { messageId: 'imported', line: 3 },
                { messageId: 'imported', line: 4 },
                { messageId: 'imported', line: 5 },
                { messageId: 'imported', line: 6 },
            ],
        },
        {
            name: 'reports namespace forwarding via member projection, shorthand, spread, Object.assign, nested objects, and exported namespaces',
            code: `import * as io from 'io';\nexport const A = { wrapped: (io.read as typeof io.read), io };\nexport const B = { ...io };\nexport const C = Object.assign({}, io, { read: () => io.read(defaults) });\nconst dispatch = { read: io.read };\nexport const D = { attachment: [dispatch, { write: io.write }] as const };\nexport namespace E { export const read = io.read; }`,
            errors: [
                { messageId: 'forwarded', line: 2 },
                { messageId: 'namespace', line: 2 },
                { messageId: 'namespace', line: 3 },
                { messageId: 'namespace', line: 4 },
                { messageId: 'forwarded', line: 5 },
                { messageId: 'forwarded', line: 6 },
                { messageId: 'forwarded', line: 7 },
            ],
        },
        {
            name: 'reports getters forwarding a field from a public class field, constructor parameter property, or sibling object property',
            code: `export class A { readonly device = open();\nget channels() { return this.device.inputChannels; } }\nexport class B { constructor(readonly device: Device) {}\nget inputChannels() { return this.device.inputChannels; } }\nexport const C = { device: open(),\nget channels() { return this.device.inputChannels; } };`,
            errors: [
                { messageId: 'forwarded', line: 2 },
                { messageId: 'forwarded', line: 4 },
                { messageId: 'forwarded', line: 6 },
            ],
        },
        {
            name: 'fixes a single-use local callable alongside imported and exported-owner members',
            code: `import { b, Owner } from 'x';\nconst a = () => 1;\nconst X = {\n    a,\n    b,\n    c: Owner.c,\n} as const;\nexport { X };`,
            output: `import { b, Owner } from 'x';\nconst X = {\n    a: () => 1,\n    b,\n    c: Owner.c,\n} as const;\nexport { X };`,
            errors: [
                { messageId: 'local', line: 4 },
                { messageId: 'imported', line: 5 },
                { messageId: 'forwarded', line: 6 },
            ],
        },
        {
            name: 'fixes a single-use local initializer immediately preceding its exported object first property',
            code: `const inputChannels = readChannels();\nexport const transform = { inputChannels, profile: updateProfile() };`,
            output: `export const transform = { inputChannels: readChannels(), profile: updateProfile() };`,
            errors: [{ messageId: 'local', line: 2 }],
        },
        {
            name: 'preserves parentheses when inlining a sequence-expression local initializer',
            code: `const inputChannels = (prepare(), readChannels());\nexport const transform = { inputChannels };`,
            output: `export const transform = { inputChannels: (prepare(), readChannels()) };`,
            errors: [{ messageId: 'local', line: 2 }],
        },
        {
            name: 'reports local forwarding without autofixing when comments or anonymous class naming would be lost',
            code: `const /* external channel order */ inputChannels = readChannels();\nexport const transform = { inputChannels };\nconst Transform = class {};\nexport const registry = { transform: Transform };`,
            errors: [
                { messageId: 'local', line: 2 },
                { messageId: 'local', line: 4 },
            ],
        },
        { name: 'reports a namespace member nested in an exported object', code: `import * as io from 'io';\nexport const X = { attachment: { read: io.read } };`, errors: [{ messageId: 'forwarded', line: 2 }] },
    ],
});

testRule('no-reexport', {
    valid: [
        { name: 'accepts a value derived from an import', code: `import { a } from 'x'; const b = a(); export { b };` },
        { name: 'accepts a named import exported as default', code: `import { config } from 'testing'; export default config;` },
    ],
    invalid: [
        { name: 'reports default-exporting an imported namespace via a local alias', code: `import * as upstream from 'upstream';\nconst exported = upstream;\nexport default exported;`, errors: [{ messageId: 'reexport', line: 3 }] },
        {
            name: 'reports destructuring or projecting members directly from an imported namespace into exports',
            code: `import * as upstream from 'upstream';\nexport const { read } = upstream;\nexport const write = upstream.write;`,
            errors: [
                { messageId: 'reexport', line: 2 },
                { messageId: 'reexport', line: 3 },
            ],
        },
        { name: 'reports re-exporting an imported binding through local constant aliases', code: `import { read } from 'upstream';\nconst first = read;\nconst second = first;\nexport { second };`, errors: [{ messageId: 'reexport', line: 4 }] },
        {
            name: 'reports export * and export type * declarations',
            code: `export * from 'domain';\nexport * as protocol from 'wire';\nexport type * from 'types';`,
            errors: [
                { messageId: 'reexport', line: 1 },
                { messageId: 'reexport', line: 2 },
                { messageId: 'reexport', line: 3 },
            ],
        },
        {
            name: 'reports named re-exports from a specifier or local import binding',
            code: `import { a } from 'x';\nexport { a };\nexport { b } from 'y';\nexport { default } from 'http';`,
            errors: [
                { messageId: 'reexport', line: 2 },
                { messageId: 'reexport', line: 3 },
                { messageId: 'reexport', line: 4 },
            ],
        },
    ],
});

testRule('single-export', {
    valid: [
        { name: 'allows companion type and value sharing the same exported name', code: `export type Entry = string; export const Entry = parse;` },
        { name: 'accepts a type the exported type reads', code: `export interface Issue { readonly message: string } export type Report = { readonly issues: readonly Issue[] };` },
        { name: 'allows transitive companion types referenced through an exported function return type', code: `type Cause = string; type Reply = { readonly cause: Cause }; const reply = (): Reply => ({ cause: '' }); export { type Cause, reply };` },
        { name: 'accepts a type the body of an unannotated arrow reads', code: `interface Reply { readonly line: string }; export type { Reply }; export const reply = () => ({ line: '' }) satisfies Reply;` },
        { name: 'allows companion type paired with default export of the same binding', code: `type Entry = string; const Entry = parse; export { type Entry }; export { Entry as default };` },
        { name: 'accepts a type the return annotation reads', code: `export interface Row { readonly id: string } export const read = (): Row => { const output: Row = { id: 'a' }; return output; };` },
        { name: 'accepts a re-exported import beside one export', code: `import { entry } from 'host'; export { entry }; export const run = start();` },
        { name: 'accepts one service class', code: `import { Context } from 'effect'; export class Cache extends Context.Service<Cache>()('Cache', { make: open }) {}` },
        { name: 'accepts one overloaded function', code: `export function read(input: string): string; export function read(input: number): number; export function read(input: string | number) { return input; }` },
    ],
    invalid: [
        { name: 'reports two unrelated exported types', code: `export type UserId = string;\nexport interface LogReader { read(): string; }`, errors: [{ messageId: 'second', line: 2 }] },
        { name: 'reports an exported type unreferenced by the primary exported function', code: `export type Unrelated = string;\nexport function read() { return 1; }`, errors: [{ messageId: 'second', line: 1 }] },
        { name: 'reports an exported type used only inside the body of a return-annotated function', code: `export type InternalLabel = string;\nexport function read(): number { const label: InternalLabel = 'abc'; return label.length; }`, errors: [{ messageId: 'second', line: 1 }] },
        { name: 'reports an exported type used only inside the body of a return-annotated arrow function', code: `export type InternalLabel = string;\nexport const read = (): number => { const label: InternalLabel = 'abc'; return label.length; };`, errors: [{ messageId: 'second', line: 1 }] },
        { name: 'reports two unrelated types in one export type specifier list', code: `type Item = string;\ntype Other = number;\nexport type { Item, Other };`, errors: [{ messageId: 'second', line: 3 }] },
        { name: 'reports a second value in an export list', code: `const a = 1;\nexport const b = 2;\nexport { a };`, errors: [{ messageId: 'second', line: 3 }] },
        { name: 'reports two exported Schema classes in the same module', code: `import { Schema } from 'effect';\nexport class A extends Schema.Class<A>('A')({}) {}\nexport class B extends Schema.Opaque<B>()(Schema.Struct({})) {}`, errors: [{ messageId: 'second', line: 3 }] },
        {
            name: 'reports additional Layer exports beside a Context.Service export',
            code: `import { Context, Layer } from 'effect';\nexport const Cache = Context.Service('Cache');\nexport const local = Layer.succeed(Cache, store);\nexport const shared = local;`,
            errors: [
                { messageId: 'second', line: 3 },
                { messageId: 'second', line: 4 },
            ],
        },
        { name: 'reports exporting the same value as both named export and default export', code: `export const entry = make();\nexport default entry;`, errors: [{ messageId: 'second', line: 2 }] },
        {
            name: 'reports an exported overloaded function beside another exported value once',
            code: `export const entry = make();\nexport function read(input: string): string;\nexport function read(input: number): number;\nexport function read(input: string | number) { return input; }`,
            errors: [{ messageId: 'second', line: 2 }],
        },
    ],
});
