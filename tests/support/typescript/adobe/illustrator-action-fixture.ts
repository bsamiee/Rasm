import { Array, Effect, FileSystem } from 'effect';
import { FixtureCache } from '#/adobe/fixture-cache';

// --- [CONSTANTS] -----------------------------------------------------------------------

const hexOf = (text: string): string =>
    Array.fromIterable(new TextEncoder().encode(text))
        .map((byte) => byte.toString(16).padStart(2, '0'))
        .join('');

// --- [COMPOSITION] ---------------------------------------------------------------------

const IllustratorActionFixture = {
    build: Effect.fn('IllustratorActionFixture.build')(function* () {
        const setName = 'RasmBenchSet';
        const actionName = 'RasmBenchSelectAll';
        const spec = { setName, actionName, version: 2 };
        const fs = yield* FileSystem.FileSystem;
        const aiaSource = [
            '/version 3',
            `/name [ ${setName.length}`,
            `\t${hexOf(setName)}`,
            ']',
            '/isOpen 1',
            '/actionCount 1',
            '/action-1 {',
            `\t/name [ ${actionName.length}`,
            `\t\t${hexOf(actionName)}`,
            '\t]',
            '\t/keyIndex 0',
            '\t/colorIndex 0',
            '\t/isOpen 1',
            '\t/eventCount 1',
            '\t/event-1 {',
            '\t\t/useRulersIn1stQuadrant 0',
            '\t\t/internalName (ai_select_all)',
            '\t\t/localizedName [ 10',
            `\t\t\t${hexOf('Select All')}`,
            '\t\t]',
            '\t\t/isOpen 0',
            '\t\t/isOn 1',
            '\t\t/hasDialog 0',
            '\t\t/parameterCount 0',
            '\t}',
            '}',
            '',
        ].join('\n');
        const outPath = yield* FixtureCache.build('illustrator-action', { extension: 'aia', spec, build: ({ path }) => fs.writeFileString(path, aiaSource) });
        return { path: outPath, setName, actionName };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { IllustratorActionFixture };
