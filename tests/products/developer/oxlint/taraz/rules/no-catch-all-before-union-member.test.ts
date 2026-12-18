import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-catch-all-before-union-member', {
    valid: [
        { name: 'allows catch-all schemas placed last or followed only by Schema.Never', code: `import { Schema } from 'effect'; Schema.Union([Schema.String, Schema.Unknown]); Schema.Union([Schema.Unknown, Schema.Never]); Schema.Union([...[Schema.String], Schema.Unknown]);` },
        {
            name: 'allows catch-all schemas in oneOf unions, with dynamic options, or before an unknown spread',
            code: `import { Schema } from 'effect'; Schema.Union([Schema.Unknown, Schema.String], { mode: 'oneOf' }); const options = { mode: 'oneOf' } as const; Schema.Union([Schema.Void, Schema.String], options); const make = (opts) => Schema.Union([Schema.Unknown, Schema.String], opts); Schema.Union([Schema.Unknown, ...rest]);`,
        },
        { name: 'allows non-Effect Schema.Union calls', code: `import { Schema } from 'other'; Schema.Union([Schema.Unknown, Schema.String]);` },
    ],
    invalid: [
        {
            name: 'suggests moving Schema.Unknown after specific union members',
            code: `import { Schema } from 'effect';\nSchema.Union([Schema.Unknown, Schema.String]);`,
            errors: [{ messageId: 'shadowed', line: 2, suggestions: [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nSchema.Union([Schema.String, Schema.Unknown]);` }] }],
        },
        {
            name: 'suggests reordering Schema.Void in a referenced const tuple passed with mode anyOf',
            code: `import { Schema } from 'effect';\nconst members = [Schema.Void, Schema.DateTimeUtcFromString] as const;\nSchema.Union(members, { mode: 'anyOf' });`,
            errors: [{ messageId: 'shadowed', line: 2, suggestions: [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nconst members = [Schema.DateTimeUtcFromString, Schema.Void] as const;\nSchema.Union(members, { mode: 'anyOf' });` }] }],
        },
        {
            name: 'suggests moving an aliased catch-all schema to the end of the union',
            code: `import { Schema } from 'effect';\nconst Fallback = Schema.Unknown;\nSchema.Union([Fallback, Schema.Array(Schema.String)]);`,
            errors: [{ messageId: 'shadowed', line: 3, suggestions: [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nconst Fallback = Schema.Unknown;\nSchema.Union([Schema.Array(Schema.String), Fallback]);` }] }],
        },
        {
            name: 'suggests swapping catch-all schemas across spread array literals',
            code: `import { Schema } from 'effect';\nSchema.Union([...[Schema.Unknown], Schema.DateTimeUtcFromString]);\nSchema.Union([Schema.Unknown, ...[Schema.String]]);`,
            errors: [
                { messageId: 'shadowed', line: 2, suggestions: [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nSchema.Union([...[Schema.DateTimeUtcFromString], Schema.Unknown]);\nSchema.Union([Schema.Unknown, ...[Schema.String]]);` }] },
                { messageId: 'shadowed', line: 3, suggestions: [{ messageId: 'shadowed', output: `import { Schema } from 'effect';\nSchema.Union([...[Schema.Unknown], Schema.DateTimeUtcFromString]);\nSchema.Union([Schema.String, ...[Schema.Unknown]]);` }] },
            ],
        },
    ],
});
