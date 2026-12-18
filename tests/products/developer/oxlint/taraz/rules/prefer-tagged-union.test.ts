import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('prefer-tagged-union', {
    valid: [
        {
            name: 'allows Schema.Union with custom discriminant via toTaggedUnion, mapMembers, nested Union, or .members access',
            code: `import { Schema as S } from 'effect'; S.Union([S.TaggedStruct('A', { kind: S.Literal('one') }), S.TaggedStruct('B', { kind: S.Literal('two') })]).pipe(S.toTaggedUnion('kind')); S.Union([S.TaggedStruct('A', {}), S.TaggedStruct('B', {})]).mapMembers(map); const Fill = S.Union([S.TaggedStruct('A', {}), S.TaggedStruct('B', {})]); S.Union([Fill, branch]).pipe(S.toTaggedUnion('_tag')); const cases = S.Union([S.TaggedStruct('X', {}), S.TaggedStruct('Y', {})]).members;`,
        },
        {
            name: 'allows Schema.Union with duplicate tags, mixed non-TaggedStruct members, or explicit mode options',
            code: `import { Schema as S } from 'effect'; S.Union([S.TaggedStruct('A', {}), S.TaggedStruct('A', { x: S.String })]); S.Union([S.TaggedStruct('A', {}), other]); S.Union([S.TaggedStruct('A', {}), S.TaggedStruct('B', {})], { mode: 'oneOf' });`,
        },
        { name: 'allows a union of cases with a mutable _tag', code: `import { Schema } from 'effect'; const Name = Schema.String; type Wire = { _tag: 'A' } | { _tag: 'B' };` },
        { name: 'allows readonly tagged type union when no Effect module is imported', code: `type Plain = { readonly _tag: 'A' } | { readonly _tag: 'B' };` },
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
