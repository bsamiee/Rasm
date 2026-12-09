import { fileURLToPath, pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { PreferencesFolder } from '@rasm/adobe-installation/preferences-folder';
import { readPreferences } from '@rasm/illustrator/preferences.node';
import { Array, Effect, Option, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIXTURES = fileURLToPath(new URL('fixtures/', import.meta.url));
const ILLUSTRATOR = { url: pathToFileURL(`${FIXTURES}Applications/Adobe Illustrator (Beta)/Adobe Illustrator.app/`), channel: Option.some('beta' as const), version: Option.some('31.1.0') } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (product: Parameters<typeof readPreferences>[0]) => readPreferences(product).pipe(Effect.provideService(PreferencesFolder, `${FIXTURES}Preferences`), Effect.provide(layer));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(readPreferences, () => {
    it.effect('reads MCP server token and shortcut set named by Illustrator build preferences', () =>
        Effect.map(read(ILLUSTRATOR), (held) => {
            assert.deepStrictEqual(Array.map(held, Struct.get('plugin')), [{ AIMCPServer: { AuthToken: 'ilst_test' }, KBSCShortcutFile: { IsPreset: true, FileName: 'Illustrator Defaults' } }]);
        }),
    );

    it.effect.each([
        { form: 'another application of version Illustrator settings folder ran', product: { ...ILLUSTRATOR, url: pathToFileURL(`${FIXTURES}Applications/Adobe After Effects (Beta)/Adobe After Effects (Beta).app/`) } },
        { form: 'release build sharing bundle name and version of Beta settings folder', product: { ...ILLUSTRATOR, channel: Option.some('release' as const), url: pathToFileURL(`${FIXTURES}Applications/Adobe Illustrator 2027/Adobe Illustrator.app/`) } },
        { form: 'build no settings folder ran', product: { ...ILLUSTRATOR, version: Option.some('31.2.0') } },
    ] as const)('reads none for $form', ({ product }) =>
        Effect.map(read(product), (held) => {
            assert.deepStrictEqual(held, []);
        }),
    );
});
