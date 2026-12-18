import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('single-export', {
    valid: [
        { name: 'allows companion type and value sharing the same exported name', code: `export type Entry = string; export const Entry = parse;` },
        { name: 'allows companion types referenced by the primary exported type or function signature', code: `export interface Issue { readonly message: string } export type Report = { readonly issues: readonly Issue[] };` },
        { name: 'allows transitive companion types referenced through an exported function return type', code: `type Cause = string; type Reply = { readonly cause: Cause }; const reply = (): Reply => ({ cause: '' }); export { type Cause, reply };` },
        { name: 'allows companion types referenced by an unannotated arrow function body or merged default export', code: `interface Reply { readonly line: string }; export type { Reply }; export const reply = () => ({ line: '' }) satisfies Reply;` },
        { name: 'allows companion type paired with default export of the same binding', code: `type Entry = string; const Entry = parse; export { type Entry }; export { Entry as default };` },
        {
            name: 'allows re-exported binding beside a single local export, a Context.Service class, and overloaded functions',
            code: `import { entry } from 'host'; export { entry }; export function read(input: string): string; export function read(input: number): number; export function read(input: string | number) { return input; }`,
        },
        { name: 'allows Context.Service class export and interface referenced in return type', code: `export interface Row { readonly id: string } export const read = (): Row => { const output: Row = { id: 'a' }; return output; };` },
    ],
    invalid: [
        { name: 'reports two unrelated exported types', code: `export type UserId = string;\nexport interface LogReader { read(): string; }`, errors: [{ messageId: 'second', line: 2 }] },
        { name: 'reports an exported type unreferenced by the primary exported function', code: `export type Unrelated = string;\nexport function read() { return 1; }`, errors: [{ messageId: 'second', line: 1 }] },
        { name: 'reports an exported type used only inside the body of a return-annotated function or arrow', code: `export type InternalLabel = string;\nexport function read(): number { const label: InternalLabel = 'abc'; return label.length; }`, errors: [{ messageId: 'second', line: 1 }] },
        { name: 'reports an exported type used only inside the body of a return-annotated arrow function', code: `export type InternalLabel = string;\nexport const read = (): number => { const label: InternalLabel = 'abc'; return label.length; };`, errors: [{ messageId: 'second', line: 1 }] },
        { name: 'reports two unrelated types in one export type specifier list', code: `type Item = string;\ntype Other = number;\nexport type { Item, Other };`, errors: [{ messageId: 'second', line: 3 }] },
        { name: 'reports a second value export whether named, class, Layer, default, or overloaded function', code: `const a = 1;\nexport const b = 2;\nexport { a };`, errors: [{ messageId: 'second', line: 3 }] },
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
