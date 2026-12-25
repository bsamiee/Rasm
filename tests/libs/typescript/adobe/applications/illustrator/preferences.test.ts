import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { readPreferences } from '@rasm/illustrator/preferences.node';
import { Effect, Option } from 'effect';
import { fakeInstallation } from '#/fake-installation';

// --- [FIXTURES] ------------------------------------------------------------------------

const SETTINGS = { 'Adobe Illustrator Prefs': '/plugin { /AIMCPServer { /AuthToken [ 9 696c73745f74657374 ] } /KBSCShortcutFile { /IsPreset 1 /FileName [ 20 496c6c7573747261746f722044656661756c7473 ] } }' };

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('readPreferences', (suite) => {
    suite.effect(
        'reads the server token and shortcut file of the settings folder its build ran',
        Effect.fnUntraced(function* () {
            const { application, library, settings } = yield* fakeInstallation(SETTINGS);
            assert.deepStrictEqual(yield* readPreferences(application).pipe(Effect.provide(AdobeInstallation.layer({ library }))), [{ folder: settings, plugin: { AIMCPServer: { AuthToken: 'ilst_test' }, KBSCShortcutFile: { IsPreset: true, FileName: 'Illustrator Defaults' } } }]);
        }),
    );

    suite.effect.each([
        { build: 'another application', change: { url: new URL('file:///Applications/Adobe%20After%20Effects%20(Beta).app/') } },
        { build: 'a release build beside beta settings', change: { channel: Option.some('release' as const) } },
        { build: 'a version the settings folder never ran', change: { version: Option.some('31.2.0') } },
        { build: 'a build of unknown version', change: { version: Option.none() } },
    ])(
        'reads none for $build',
        Effect.fnUntraced(function* ({ change }) {
            const { application, library } = yield* fakeInstallation(SETTINGS);
            assert.isEmpty(yield* readPreferences({ ...application, ...change }).pipe(Effect.provide(AdobeInstallation.layer({ library }))));
        }),
    );
});
