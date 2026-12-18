import { assert, describe, it } from '@effect/vitest';
import { readDocuments } from '@rasm/aftereffects/scripting/declarations';
import { Effect, Option, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DOCUMENTED = [
    '{"name":"Layer","description":"Layer object","properties":[{"Name":"opacity","Type":"number","Access":"RW","Min Version":"25.0","Description":"Opacité de la couche ✓"},{"Name":"id","Type":"  number ","Access":"R","Min Version":" ","Description":""}],"methods":[]}',
    '{"name":"Overview","description":null,"properties":[],"methods":[]}',
    '{"name":"Comp","description":null,"properties":[],"methods":[{"name":"layer","returns":"Layer","since":"24.1","description":"Find a layer","parameters":[{"Name":"index","Type":" number ","Description":"One-based index"}]}]}',
].join('\n');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(readDocuments, () => {
    it.effect(
        'indexes only documents declaring a property or method',
        Effect.fnUntraced(function* () {
            const { index, definition } = yield* readDocuments(DOCUMENTED);
            assert.deepStrictEqual(index.classes, ['Comp', 'Layer']);
            const missing = yield* Effect.flip(definition('Overview'));
            assert.deepStrictEqual([missing.reason._tag, missing.subject, missing.candidates], ['Missing', 'class or enumeration', ['Layer', 'Comp']]);
        }),
    );

    it.effect(
        'retains access and version while omitting blank prose on properties',
        Effect.fnUntraced(function* () {
            const { definition } = yield* readDocuments(DOCUMENTED);
            const documented = yield* definition('Layer');
            assert.deepStrictEqual(documented.fields.map(Struct.pick(['name', 'type', 'readonly', 'version', 'description'])), [
                { name: 'opacity', type: Option.some('number'), readonly: false, version: Option.some('25.0'), description: Option.some('Opacité de la couche ✓') },
                { name: 'id', type: Option.some('number'), readonly: true, version: Option.none(), description: Option.none() },
            ]);
        }),
    );
});
