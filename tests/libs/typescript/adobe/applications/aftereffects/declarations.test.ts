import { assert, describe, it } from '@effect/vitest';
import { AfterEffectsDeclarations } from '@rasm/aftereffects/declarations.node';
import { Effect, Option, Struct } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(AfterEffectsDeclarations.decode, () => {
    it.effect(
        'leaves out a page documenting no property or method',
        Effect.fnUntraced(function* () {
            const { index, definition } = yield* AfterEffectsDeclarations.decode(
                ['{"name":"Overview","description":null,"properties":[],"methods":[]}', '{"name":"Comp","description":null,"properties":[],"methods":[{"name":"layer","returns":"Layer","since":"24.1","description":"Find a layer","parameters":[]}]}'].join('\n'),
            );
            assert.deepStrictEqual(index.classes, ['Comp']);
            assert.strictEqual((yield* Effect.flip(definition('Overview'))).reason._tag, 'Missing');
        }),
    );

    it.effect(
        'reads access, version and prose of a property, and a blank cell as none',
        Effect.fnUntraced(function* () {
            const { definition } = yield* AfterEffectsDeclarations.decode(
                '{"name":"Layer","description":"Layer object","properties":[{"Name":"opacity","Type":"number","Access":"RW","Min Version":"25.0","Description":"Opacité de la couche ✓"},{"Name":"id","Type":"  number ","Access":"R","Min Version":" ","Description":""}],"methods":[]}',
            );
            const { fields } = yield* definition('Layer');
            assert.deepStrictEqual(fields.map(Struct.pick(['name', 'type', 'readonly', 'version', 'description'])), [
                { name: 'opacity', type: Option.some('number'), readonly: false, version: Option.some('25.0'), description: Option.some('Opacité de la couche ✓') },
                { name: 'id', type: Option.some('number'), readonly: true, version: Option.none(), description: Option.none() },
            ]);
        }),
    );
});
