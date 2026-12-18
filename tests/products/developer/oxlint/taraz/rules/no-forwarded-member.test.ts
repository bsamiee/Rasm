import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-forwarded-member', {
    valid: [
        {
            name: 'allows static helpers reading protected, private, decorated, transformed, shadowed, async, overloaded, or unknown-type factory results',
            code: `class Base { protected name = ''; } export class A extends Base { static parse() { return new A(); } static nameOf() { return A.parse().name; } } export class B { static parse(input: string) { return read(input); } static nameOf(input: string) { return B.parse(input).name; } } export class C { constructor(protected readonly name: string) {} static parse(input: string) { return new C(input); } static nameOf(input: string) { return C.parse(input).name; } } export class D { private static parse(input: string) { return { name: input }; } static nameOf(input: string) { return D.parse(input).name; } } export class E { static parse(input: string) { return { name: input }; } static nameOf(input: string) { return E.parse(input.trim()).name; } } export class F { static parse(input: string) { return { name: input }; } static async nameOf(input: string) { return F.parse(input).name; } } export class G { private readonly name = ''; static parse(input: string) { return new G(input); } static nameOf(input: string) { return G.parse(input).name; } } export class H { static parse(input: string) { return { name: input }; } static nameOf(input: string): string; static nameOf(input: string) { return H.parse(input).name; } }`,
        },
        {
            name: 'allows static helpers with parameter decorators or shadowed class parameter',
            code: `export class A { static parse(input: string) { return { name: input }; } static nameOf(@Inject() input: string) { return A.parse(input).name; } } export class B { static parse(input: string) { return { name: input }; } static nameOf(B: Source) { return B.parse(B).name; } }`,
        },
        {
            name: 'allows non-static fields, self-referential getters, namespaces, unexported owners, optional chaining, and enum value maps',
            code: `import { FillRule } from 'clipper2-ts'; import { Span } from 'text'; import { host } from 'sdk'; const read = (code: number) => code + 2; export class Decoder { readonly read = read; } export const Reflector = { get self() { return Reflector; } }; export namespace State { export const read = () => 1; } const receiver = { read: () => 1 }; export const entry = { read: receiver.read }; class Device { static read() { return 1; } } export type { Device }; export const driver = { read: Device.read }; export const Polygon = { fillRule: { nonzero: FillRule.NonZero, evenodd: FillRule.EvenOdd } as const satisfies Record<FillMode, FillRule> }; export const Kerning = { units: Span.graphemes, calibrate: (face) => calibrate(face) }; export const Optional = { read: host?.read };`,
        },
        {
            name: 'allows recursive or multi-use locals, private or protected receivers, getters paired with setters, and overridden spreads',
            code: `const a = (n: number): number => (n > 0 ? a(n - 1) : 0); export const X = { a, b: a(1) } as const; const { A, B } = make(); export const Y = { A, B, c: new Set<number>() }; export class Transform { readonly #device = open(); get inputChannels() { return this.#device.inputChannels; } } export class WithSetter { readonly device = open(); get channels() { return this.device.inputChannels; } set channels(value: number) { this.device.configure(value); } } export const ObjWithSetter = { device: open(), set channels(value: number) { this.device.configure(value); }, get channels() { return this.device.inputChannels; } }; const initial = { device: open(1), get channels() { return this.device.inputChannels; } }; export const Overridden = { ...initial, device: open(2) }; export class PrivateField { constructor(private readonly device: Device) {} get inputChannels() { return this.device.inputChannels; } } export class DeviceBase { protected static inputChannels = 4; } export class SubDevice extends DeviceBase { static get inputChannels() { return DeviceBase.inputChannels; } }`,
        },
        {
            name: 'allows locals separated by effects, placed after other properties, used in getters, typed by satisfies, or named __proto__',
            code: `const inputChannels = readChannels(); updateProfile(); export const first = { inputChannels }; const delayed = readChannels(); export const second = { profile: updateProfile(), delayed }; const getterLocal = readChannels(); export class Transform { get inputChannels() { return getterLocal; } } declare function mode<T extends 'read' | 'write' = 'read'>(): T; const access = mode(); export const Mode = { access } satisfies { access: 'read' | 'write' }; const __proto__ = () => 0; export const Proto = { __proto__ };`,
        },
        { name: 'allows shadowed Object.assign on an exported object', code: `import { read } from 'io'; const Object = { assign: (target, defaults, handler) => handler() }; export const X = Object.assign({}, { read }, build);` },
        {
            name: 'allows later overrides, setter targets, private static options, and spreads',
            code: `import { read } from 'io'; export const A = Object.assign({}, { read }, { read: () => read(defaults) }); export const B = Object.fromEntries([['read', read], ['read', () => read(defaults)]]); export const C = Object.fromEntries([['read', read], ...overrides]); export const D = Object.assign({ set read(operation) { register(operation); } }, { read }); export class E { private static options = { read }; } export const F = { read, ...overrides }; export const G = { set read(path: string) { use(path); }, get read() { return wrap(read); } };`,
        },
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
    ],
});
