import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('prefer-schema-tag', {
    valid: [
        {
            name: 'allows decoding defaults alone, dynamic call values, and intermediate pipe steps',
            code: `import { Effect, Schema } from 'effect'; Schema.Literal('A').pipe(Schema.withDecodingDefaultKey(Effect.succeed('A'))); Schema.Literal(value()).pipe(Schema.withConstructorDefault(Effect.succeed(value()))); Schema.Literal('A').pipe(customize, Schema.withConstructorDefault(Effect.succeed('A')));`,
        },
        { name: 'allows distinct values under Object.is (0 vs -0 and 1n vs 1) or non-Effect succeed', code: `import { Effect, Schema } from 'effect'; Schema.Literal(0).pipe(Schema.withConstructorDefault(Effect.succeed(-0))); Schema.Literal(1n).pipe(Schema.withConstructorDefault(Effect.succeed(1)));` },
        { name: 'allows unimported Effect.succeed in constructor default', code: `import { Schema } from 'effect'; Schema.Literal(true).pipe(Schema.withConstructorDefault(Effect.succeed(true)));` },
    ],
    invalid: [
        {
            name: 'fixes piped Schema.Literal with matching constructor default to Schema.tag and drops unused Effect import',
            code: `import { Schema, Effect } from 'effect'; Schema.Literal('A').pipe(Schema.withConstructorDefault(Effect.succeed('A' as const)));`,
            output: `import { Schema } from 'effect'; Schema.tag('A');`,
            errors: [{ messageId: 'tag', line: 1 }],
        },
        {
            name: 'fixes curried Schema.withConstructorDefault(Effect.succeed)(Schema.Literal) to Schema.tag',
            code: `import { Schema, Effect } from 'effect';\nSchema.withConstructorDefault(Effect.succeed('A' as const))(Schema.Literal('A'));`,
            output: `import { Schema } from 'effect';\nSchema.tag('A');`,
            errors: [{ messageId: 'tag', line: 2 }],
        },
        {
            name: 'fixes pipe() over submodule imports while preserving later pipe stages',
            code: `import { pipe } from 'effect'; import { Literal, withConstructorDefault } from 'effect/Schema'; import { succeed } from 'effect/Effect'; const value = 5; pipe(Literal(value), withConstructorDefault(succeed(5)), map);`,
            output: `import { Schema, pipe } from 'effect';   const value = 5; pipe(Schema.tag(value), map);`,
            errors: [{ messageId: 'tag', line: 1 }],
        },
        {
            name: 'preserves Schema.withDecodingDefaultKey when rewriting constructor default to Schema.tag',
            code: `import { Schema, Effect } from 'effect'; Schema.Literal(1).pipe(Schema.withDecodingDefaultKey(Effect.succeed(1)), Schema.withConstructorDefault(Effect.succeed(1 as const)));`,
            output: `import { Schema, Effect } from 'effect'; Schema.withDecodingDefaultKey(Schema.tag(1), Effect.succeed(1));`,
            errors: [{ messageId: 'tag', line: 1 }],
        },
        {
            name: 'matches statically equal bigint constants expressed in different radices',
            code: `import { Schema, Effect } from 'effect';\nconst version = 0x10n;\nSchema.Literal(version).pipe(Schema.withConstructorDefault(Effect.succeed(16n)));`,
            output: `import { Schema } from 'effect';\nconst version = 0x10n;\nSchema.tag(version);`,
            errors: [{ messageId: 'tag', line: 3 }],
        },
    ],
});
