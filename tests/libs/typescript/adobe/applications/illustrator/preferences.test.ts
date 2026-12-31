import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { readIllustratorPreferences } from '@rasm/illustrator/preferences.node';
import { Effect, Option, Schema } from 'effect';
import { fakeInstallation } from '#/fake-installation';

// --- [TYPES] ---------------------------------------------------------------------------

const Units = Schema.Struct({ rulerType: Schema.FiniteFromString });

// --- [FIXTURES] ------------------------------------------------------------------------

const PREFERENCES = '/rulerType 2 /plugin { /AIMCPServer {} }';

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('readIllustratorPreferences', (suite) => {
    suite.effect.each(['Adobe Illustrator Prefs', 'Adobe Illustrator 環境設定'])(
        'reads what a caller asks of %s, in the settings folder its build ran',
        Effect.fnUntraced(function* (name) {
            const { application, library, settings } = yield* fakeInstallation({ [name]: PREFERENCES, 'Adobe Illustrator Cloud Prefs': '/rulerType 5' });
            assert.deepStrictEqual(yield* readIllustratorPreferences(application, Units).pipe(Effect.provide(AdobeInstallation.layer({ library }))), [{ folder: settings, preferences: { rulerType: 2 } }]);
        }),
    );

    suite.effect.each([
        { build: 'another application', change: { url: new URL('file:///Applications/Adobe%20After%20Effects%20(Beta).app/') } },
        { build: 'a release build beside beta settings', change: { channel: Option.some('release' as const) } },
        { build: 'a version the settings folder never ran', change: { version: Option.some('31.2.0') } },
        { build: 'a build of unknown version', change: { version: Option.none() } },
        { build: 'a build that has written no preferences yet', settings: {} },
    ])(
        'reads none for $build',
        Effect.fnUntraced(function* ({ change = {}, settings = { 'Adobe Illustrator Prefs': PREFERENCES } }) {
            const { application, library } = yield* fakeInstallation(settings);
            assert.isEmpty(yield* readIllustratorPreferences({ ...application, ...change }, Units).pipe(Effect.provide(AdobeInstallation.layer({ library }))));
        }),
    );
});
