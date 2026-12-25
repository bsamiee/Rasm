import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-tagged-enum-copy', {
    valid: [
        { name: 'accepts reading named cases by a pattern', code: `import { Data } from 'effect'; const { Open, Closed, $match } = Data.taggedEnum<State>();` },
        { name: 'accepts spreading one built case', code: `import { Data } from 'effect'; const { Open } = Data.taggedEnum<State>(); const copy = { ...Open({}) };` },
        { name: 'accepts an object naming one case', code: `import { taggedEnum } from 'effect/Data'; const cases = taggedEnum(); const named = { Start: cases.Start };` },
        { name: 'accepts Object.assign without a source', code: `import { Data } from 'effect'; const cases = Data.taggedEnum(); Object.assign(cases);` },
        { name: 'accepts Object.assign from empty sources', code: `import { Data } from 'effect'; const cases = Data.taggedEnum(); Object.assign(cases, {}, null, undefined);` },
        { name: 'ignores a parameter that shadows the cases', code: `import { Data } from 'effect'; const cases = Data.taggedEnum(); function use(cases) { return { ...cases }; }` },
        { name: 'ignores a variable reassigned from the cases', code: `import { Data } from 'effect'; const cases = Data.taggedEnum(); let source = cases; source = { Open }; const copy = { ...source };` },
        { name: 'ignores a property defined on another object', code: `import { Data } from 'effect'; const cases = Data.taggedEnum(); const definition = { value: handler }; Object.defineProperty(other, 'handle', definition);` },
    ],
    invalid: [
        { name: 'reports spreading a taggedEnum result directly into an object literal', code: `import { Data } from 'effect';\nconst copy = { ...Data.taggedEnum<State>() };`, errors: [{ messageId: 'copy', line: 2 }] },
        {
            name: 'reports rest destructuring in declaration or assignment from an aliased taggedEnum',
            code: `import { taggedEnum as make } from 'effect/Data';\nconst cases = make<State>();\nconst names = cases;\nconst { Open, ...others } = names;\n({ ...rest } = cases);`,
            errors: [
                { messageId: 'copy', line: 4 },
                { messageId: 'copy', line: 5 },
            ],
        },
        {
            name: 'reports enumerating taggedEnum keys via Object.keys, globalThis.Object.entries, or Reflect.ownKeys',
            code: `import * as E from 'effect';\nlet cases = E.Data.taggedEnum<State>();\nObject.keys(cases);\nglobalThis.Object['entries'](cases);\nReflect.ownKeys(cases);`,
            errors: [
                { messageId: 'copy', line: 3 },
                { messageId: 'copy', line: 4 },
                { messageId: 'copy', line: 5 },
            ],
        },
        {
            name: 'reports Object.assign copying from a taggedEnum as copy and writing onto it as overwrite',
            code: `import * as Data from 'effect/Data';\nconst cases = Data.taggedEnum<State>();\nObject.assign({}, cases);\nObject.assign(cases, helpers);`,
            errors: [
                { messageId: 'copy', line: 3 },
                { messageId: 'overwrite', line: 4 },
            ],
        },
        {
            name: 'reports attaching properties to a taggedEnum via member assignment, Object.defineProperty, or Reflect.defineProperty',
            code: `import { Data } from 'effect';\nconst extended = Data.taggedEnum<State>() as Handlers;\nextended.handle = handler;\nconst cases = Data.taggedEnum<State>();\nObject.defineProperty(cases, 'handle', { value: handler });\nReflect.defineProperty(cases, 'handle', { value: handler });`,
            errors: [
                { messageId: 'overwrite', line: 3 },
                { messageId: 'overwrite', line: 5 },
                { messageId: 'overwrite', line: 6 },
            ],
        },
    ],
});

testRule('prefer-tagged-union', {
    valid: [
        { name: 'accepts a union tagged by another field', code: `import { Schema as S } from 'effect'; S.Union([S.TaggedStruct('A', { kind: S.Literal('one') }), S.TaggedStruct('B', { kind: S.Literal('two') })]).pipe(S.toTaggedUnion('kind'));` },
        { name: 'accepts a union whose members are mapped', code: `import { Schema as S } from 'effect'; S.Union([S.TaggedStruct('A', {}), S.TaggedStruct('B', {})]).mapMembers(map);` },
        { name: 'accepts a union whose members are read', code: `import { Schema as S } from 'effect'; const cases = S.Union([S.TaggedStruct('A', {}), S.TaggedStruct('B', {})]).members;` },
        { name: 'accepts a union another union lists', code: `import { Schema as S } from 'effect'; const Fill = S.Union([S.TaggedStruct('A', {}), S.TaggedStruct('B', {})]); S.Union([Fill, branch]);` },
        { name: 'accepts members that repeat a tag', code: `import { Schema as S } from 'effect'; S.Union([S.TaggedStruct('A', {}), S.TaggedStruct('A', { x: S.String })]);` },
        { name: 'accepts a member that is no tagged struct', code: `import { Schema as S } from 'effect'; S.Union([S.TaggedStruct('A', {}), other]);` },
        { name: 'accepts a union with options', code: `import { Schema as S } from 'effect'; S.Union([S.TaggedStruct('A', {}), S.TaggedStruct('B', {})], { mode: 'oneOf' });` },
        { name: 'allows a union of cases with a mutable _tag', code: `import { Schema } from 'effect'; const Name = Schema.String; type Wire = { _tag: 'A' } | { _tag: 'B' };` },
    ],
    invalid: [
        {
            name: 'fixes Schema.Union of distinct Schema.TaggedStruct cases to Schema.TaggedUnion',
            code: `import { Schema as S } from 'effect';\nconst Event = S.Union([S.TaggedStruct('Read', { id: S.Number }), S.TaggedStruct('Write', {})]);`,
            output: `import { Schema as S } from 'effect';\nconst Event = S.TaggedUnion({ Read: { id: S.Number }, Write: {} });`,
            errors: [{ messageId: 'schema', line: 2 }],
        },
        { name: 'reports a readonly _tag union type alias in an Effect module as data', code: `import { Schema } from 'effect';\nconst Name = Schema.String;\ntype Result = { readonly '_tag': 'Left'; readonly value: number } | { readonly _tag: 'Right' };`, errors: [{ messageId: 'data', line: 3 }] },
    ],
});
