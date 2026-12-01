import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { PreferencesFolder } from '@rasm/creative-cloud-installation/preferences.node';
import { Effect, FileSystem, Option, Path } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WRITTEN = ['Adobe Illustrator 31.1.0 Beta Settings/en_US/.runConfig', 'Adobe Illustrator 31.0.0 Settings/en_US/.runConfig'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const found = Effect.fnUntraced(
    function* (bundle: string, channel: 'release' | 'beta') {
        const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const folder = yield* files.makeTempDirectoryScoped();
        yield* Effect.forEach(WRITTEN, (file) => Effect.andThen(files.makeDirectory(path.dirname(path.join(folder, file)), { recursive: true }), files.writeFileString(path.join(folder, file), '{}')), { discard: true });
        const listed = yield* Effect.provideService(PreferencesFolder.files({ url: pathToFileURL(`/Applications/${bundle}/`), channel: Option.some(channel) }, '*/.runConfig'), PreferencesFolder, folder);
        return listed.map((file) => path.relative(folder, file));
    },
    Effect.scoped,
    Effect.provide(layer),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('PreferencesFolder.files', () => {
    it.effect.each([
        { form: 'a Beta build in the Beta settings folder of its bundle name', bundle: 'Adobe Illustrator (Beta)/Adobe Illustrator.app', channel: 'beta', expected: [WRITTEN[0]] },
        { form: 'a release build in the release settings folder sharing its bundle name', bundle: 'Adobe Illustrator 2027/Adobe Illustrator.app', channel: 'release', expected: [WRITTEN[1]] },
        { form: 'no file for another bundle name', bundle: 'Adobe After Effects (Beta)/Adobe After Effects (Beta).app', channel: 'beta', expected: [] },
    ] as const)('finds $form', ({ bundle, channel, expected }) =>
        Effect.map(found(bundle, channel), (listed) => {
            assert.deepStrictEqual(listed, [...expected]);
        }),
    );
});
