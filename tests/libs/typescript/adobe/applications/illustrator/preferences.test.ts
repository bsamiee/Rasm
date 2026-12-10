import { assert, describe, it } from '@effect/vitest';
import { readPreferences } from '@rasm/illustrator/preferences.node';
import { Effect, Option, Schema } from 'effect';
import { Fixture } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(readPreferences, () => {
    it.effect('reads the token, shortcut set, preset flag and originating folder for a matching build', () =>
        Effect.map(readPreferences(Fixture.preset.product).pipe(Fixture.withPreferences(Fixture.preset.preferences)), (held) => {
            assert.deepStrictEqual(held, [{ folder: `${Fixture.preset.preferences}/Adobe Illustrator 31.1.0 Beta Settings/en_US`, plugin: { AIMCPServer: { AuthToken: 'ilst_test' }, KBSCShortcutFile: { IsPreset: true, FileName: 'Illustrator Defaults' } } }]);
        }),
    );

    it.effect.each([
        { form: 'another application of version Illustrator settings folder ran', product: { ...Fixture.preset.product, url: new URL('file:///Applications/Adobe%20After%20Effects%20(Beta).app/') } },
        { form: 'release build sharing bundle name and version of Beta settings folder', product: { ...Fixture.preset.product, channel: Option.some('release' as const) } },
        { form: 'build that no settings folder ran', product: { ...Fixture.preset.product, version: Option.some('31.2.0') } },
        { form: 'build without a known version', product: { ...Fixture.preset.product, version: Option.none() } },
    ] as const)('reads none for $form', ({ product }) => Effect.map(readPreferences(product).pipe(Fixture.withPreferences(Fixture.preset.preferences)), (held) => assert.deepStrictEqual(held, [])));

    it.effect.each([
        { form: 'custom shortcut file with no token', prefs: '/plugin { /KBSCShortcutFile { /IsPreset 0 /FileName [ 6 4d7953657473 ] } }', plugin: { KBSCShortcutFile: { IsPreset: false, FileName: 'MySets' } } },
        { form: 'MCP token with no shortcut choice', prefs: '/plugin { /AIMCPServer { /AuthToken < 3 616263 > } }', plugin: { AIMCPServer: { AuthToken: 'abc' } } },
        { form: 'neither optional plugin setting', prefs: '/plugin {}', plugin: {} },
    ])(
        'reads $form',
        Effect.fnUntraced(function* ({ prefs, plugin }) {
            const { product, preferences } = yield* Fixture.layout({ [`${Fixture.settings}/.runConfig`]: Fixture.ran, [`${Fixture.settings}/Adobe Illustrator Prefs`]: prefs });
            assert.deepStrictEqual(yield* readPreferences(product).pipe(Fixture.withPreferences(preferences)), [{ folder: `${preferences}/Adobe Illustrator 31.1.0 Beta Settings/en_US`, plugin }]);
        }),
    );

    it.effect.each([
        { form: 'malformed .runConfig JSON', config: '{"31.1.0":', prefs: '/plugin {}', diagnostic: 'JSON' },
        { form: 'non-record .runConfig JSON', config: '[]', prefs: '/plugin {}', diagnostic: 'object' },
        { form: 'missing plugin root', config: Fixture.ran, prefs: '/other {}', diagnostic: 'plugin' },
        { form: 'invalid preset flag', config: Fixture.ran, prefs: '/plugin { /KBSCShortcutFile { /IsPreset 2 /FileName [ 1 61 ] } }', diagnostic: 'IsPreset' },
    ])(
        'rejects $form',
        Effect.fnUntraced(function* ({ config, prefs, diagnostic }) {
            const { product, preferences } = yield* Fixture.layout({ [`${Fixture.settings}/.runConfig`]: config, [`${Fixture.settings}/Adobe Illustrator Prefs`]: prefs });
            const error = yield* Effect.flip(readPreferences(product).pipe(Fixture.withPreferences(preferences)));
            assert.instanceOf(error, Schema.SchemaError);
            assert.include(error.message.toLowerCase(), diagnostic.toLowerCase());
        }),
    );
});
