import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { findUxpLogs } from '@rasm/uxp/logs.node';
import { UxpPackage } from '@rasm/uxp/package.node';
import { Effect, Option, Path, Record } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const LOGS = 'Library/Logs/Adobe';

// --- [FIXTURES] ------------------------------------------------------------------------

const found = Effect.fnUntraced(function* (application: { readonly name: string; readonly version: string }, folders: readonly string[]) {
    const [path, home] = yield* Effect.all([Path.Path, temporaryFolder(Record.fromIterableWith(folders, (folder) => [`${LOGS}/${folder}/UXPLogs_1.log`, '']))]);
    const logs = yield* findUxpLogs({ name: application.name, version: Option.some(application.version) }).pipe(Effect.provideService(UxpPackage.Machine, { platform: 'darwin', home }));
    return { logs, at: (folder: string) => pathToFileURL(path.join(home, LOGS, folder)) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('findUxpLogs', (suite) => {
    suite.effect.each([
        { version: '27.11', expected: 'Adobe Photoshop/27.11' },
        { version: '27.10', expected: 'Adobe Photoshop' },
    ])(
        'reads the longest whole-word folder of the application name, inside its version folder when one exists: $expected',
        Effect.fnUntraced(function* ({ version, expected }) {
            const { logs, at } = yield* found({ name: 'Adobe Photoshop 2026', version: '27.11.3' }, ['Adobe', 'Photoshop', 'Adobe Photos', 'Adobe Photoshop Legacy', '---', `Adobe Photoshop/${version}`]);
            assert.deepStrictEqual(logs, [{ url: at(expected), glob: 'UXPLogs_*.log' }]);
        }),
    );

    suite.effect.each([
        { partition: 'no log folder', folders: [] },
        { partition: 'no whole-word match', folders: ['Photoshop', 'Adobe AfterEffects', '---'] },
    ])(
        'finds no logs for $partition',
        Effect.fnUntraced(function* ({ folders }) {
            const { logs } = yield* found({ name: 'AdobeIllustrator', version: '29.2.0' }, folders);
            assert.deepStrictEqual(logs, []);
        }),
    );
});
