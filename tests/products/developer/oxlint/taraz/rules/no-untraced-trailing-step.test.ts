import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-untraced-trailing-step', {
    valid: [
        {
            name: 'allows trailing Effect combinators and effect-returning Stream or Layer consumers',
            code: `import { Effect, Layer, Stream } from 'effect'; Effect.fn('a')(function* () {}, Effect.scoped); Effect.fn('drain')(function* () { return stream; }, Stream.unwrap, Stream.runDrain); Effect.fn('launch')(function* () { return layer; }, Layer.unwrap, Layer.launch);`,
        },
        { name: 'allows unnamed Effect.fn ending in Stream.unwrap because no span is attached', code: `import { Effect, Stream } from 'effect'; Effect.fn(function* () { return stream; }, Stream.unwrap);` },
    ],
    invalid: [{ name: 'reports Stream.unwrap as the trailing step of a named Effect.fn', code: `import { Effect, Stream } from 'effect';\nEffect.fn('a')(function* () {}, Stream.unwrap);`, errors: [{ messageId: 'untraced', line: 2 }] }],
});
