import { assert, describe, it } from '@effect/vitest';
import { readManifest } from '@rasm/mediaencoder/scripting/declarations.node';
import { Array, Effect, Option, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCRIPTED = '[{"name":"EncoderManager","properties":null,"methods":[{"propKind":"constructor"},{"name":"encode","dataType":"boolean","propKind":"instance","async":"false","params":[{"name":"preset","dataType":"","optional":"true"},{"dataType":"string","optional":"false"}]}]}]';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(readManifest, () => {
    it.effect(
        'reads a class with a constructor entry as constructible and names an unnamed parameter by its position',
        Effect.fnUntraced(function* () {
            const { definition } = yield* readManifest(SCRIPTED);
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
