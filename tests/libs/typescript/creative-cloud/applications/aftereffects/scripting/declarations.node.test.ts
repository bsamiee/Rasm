import { assert, describe, it } from '@effect/vitest';
import { readDocuments } from '@rasm/aftereffects/scripting/declarations.node';
import { Array, Effect, Option, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DOCUMENTED = [
    '{"name":"Layer","description":"A layer","properties":[{"Name":"opacity","Type":"number","Access":"RW","Min Version":"25.0","Description":"Opacité de la couche ✓"}],"methods":[]}',
    '{"name":"Overview","description":null,"properties":[],"methods":[]}',
    '{"name":"Comp","description":null,"properties":[],"methods":[{"name":"duplicate","returns":"Comp","since":null,"description":null,"parameters":[]}]}',
].join('\n');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(readDocuments, () => {
    it.effect('reads each NDJSON row with members as a class, and indexes no row without members', () =>
        Effect.gen(function* () {
            const { index, definition } = yield* readDocuments(DOCUMENTED);
            const [layered, composed] = yield* Effect.all([definition('Layer'), definition('Comp')]);
            assert.deepStrictEqual(
                [index.classes, Array.map(layered.fields, Struct.pick(['name', 'readonly', 'version', 'description'])), Array.map(composed.methods, Struct.get('name'))],
                [['Comp', 'Layer'], [{ name: 'opacity', readonly: false, version: Option.some('25.0'), description: Option.some('Opacité de la couche ✓') }], ['duplicate']],
            );
        }),
    );
});
