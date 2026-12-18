import { assert, describe, it } from '@effect/vitest';
import { readPreferences } from '@rasm/illustrator/preferences.node';
import { Effect, Option } from 'effect';
import { Fixture } from '#/installed-application';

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
});
