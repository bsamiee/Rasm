import { assert, describe, it } from '@effect/vitest';
import { MediaEncoderDeclarations } from '@rasm/mediaencoder/scripting/declarations';
import { Array, Effect, Option, Struct } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(MediaEncoderDeclarations.decode, () => {
    it.effect(
        'reads class with constructor entry as constructible and names unnamed parameter by position',
        Effect.fnUntraced(function* () {
            const { definition } = yield* MediaEncoderDeclarations.decode(
                '[{"name":"EncoderManager","properties":null,"methods":[{"propKind":"constructor"},{"name":"encode","dataType":"boolean","propKind":"instance","async":"false","params":[{"name":"preset","dataType":"","optional":"true"},{"dataType":"string","optional":"false"}]}]}]',
            );
            const { constructible, methods } = yield* definition('EncoderManager');
            assert.deepStrictEqual(
                [constructible, Array.map(methods, Struct.get('name')), Array.map(methods[0]?.parameters ?? [], Struct.pick(['name', 'type', 'optional']))],
                [
                    true,
                    ['encode'],
                    [
                        { name: 'preset', type: Option.none(), optional: true },
                        { name: 'arguments[1]', type: Option.some('string'), optional: false },
                    ],
                ],
            );
        }),
    );
});
