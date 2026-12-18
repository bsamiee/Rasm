import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-aliased-binding', {
    valid: [
        { name: 'allows renaming a reserved keyword import or non-identifier key', code: `import { delete as remove } from 'x'; const { 'data-id': id } = node; export { remove, id };` },
        { name: 'allows disambiguating colliding imports', code: `import { join } from 'a'; import { join as joinText } from 'b'; export { join, joinText };` },
        { name: 'allows discarding an omitted rest property', code: `const { a: omitted, ...rest } = source; export { rest };` },
        { name: 'allows avoiding scope shadowing for destructured keys, imports, and types', code: `import { mode as active } from 'x'; function read(mode) { const { mode: own } = other; return [active, mode, own]; } type Alias = Registry.Item; function pick<Registry>(item: Alias) { return item; }` },
        { name: 'allows aliasing an import whose original name is exported locally', code: `import { render as renderSdk } from 'host'; export const render = (page) => renderSdk(page);` },
        { name: 'allows companion type-value declarations and transformed type aliases', code: `type Target = State; const Target = make(State); type Swapped<A, B> = Pair<B, A>; type Rec = List<Rec>;` },
        {
            name: 'allows narrowed snapshots, instantiated references, indirect eval, and re-exports',
            code: `import { Effect } from 'effect'; import { port } from 'x'; if (port !== null) { const own = port; run(() => own.close()); } const op = Effect.map<Result>; const indirect = eval; export { op, indirect }; export { alias as next } from 'y';`,
        },
    ],
    invalid: [
        { name: 'fixes an unnecessary import alias', code: `import { a as b } from 'x';\nuse(b);`, output: `import { a } from 'x';\nuse(a);`, errors: [{ messageId: 'aliased', line: 1 }] },
        { name: 'reports an import aliased only to dodge a private local name', code: `import { it as base } from 'testing';\nconst it = base.extend(Workspace);\nit('renders', check);`, errors: [{ messageId: 'collision', line: 1 }] },
        { name: 'fixes a renamed destructured property including computed string keys', code: `const { ['left']: first } = pair;\nuse(first);`, output: `const { left } = pair;\nuse(left);`, errors: [{ messageId: 'aliased', line: 1 }] },
        { name: 'fixes a local const aliasing a fixed binding', code: `const a = 1;\nconst b = a;\nuse(b);`, output: `const a = 1;\nuse(a);`, errors: [{ messageId: 'aliased', line: 2 }] },
        { name: 'reports an aliased local export specifier', code: `const c = 1;\nexport { c as d };`, errors: [{ messageId: 'aliased', line: 2 }] },
        { name: 'fixes a transparent primitive or import type alias', code: `type Name = string;\nuse<Name>();`, output: `use<string>();`, errors: [{ messageId: 'aliased', line: 1 }] },
        { name: 'fixes an import-equals namespace type alias', code: `import Alias = Registry.Exported;\nuse<Alias>();`, output: `use<Registry.Exported>();`, errors: [{ messageId: 'aliased', line: 1 }] },
        { name: 'reports a transparent generic type alias without autofixing', code: `type Alias<A, B> = (Registry.Entry<A, B>);\nuse<Alias<number, string>>();`, errors: [{ messageId: 'aliased', line: 1 }] },
        { name: 'fixes an Effect module member alias', code: `import { Effect } from 'effect';\nconst operation = Effect.map;\ncompose(operation, operation);`, output: `import { Effect } from 'effect';\ncompose(Effect.map, Effect.map);`, errors: [{ messageId: 'aliased', line: 2 }] },
    ],
});
