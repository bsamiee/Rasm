import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { assert, describe, it } from '@effect/vitest';
import { findUxpLogs } from '@rasm/uxp/logs.node';
import { UxpPackage } from '@rasm/uxp/package.node';
import { Effect, FileSystem, Option, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MACHINE = { platform: 'darwin', home: '/Users/fixture' } as const;
const LOGS = join(MACHINE.home, 'Library', 'Logs', 'Adobe');

// --- [OPERATIONS] ----------------------------------------------------------------------

const filesystem = (directories: Record.ReadonlyRecord<string, readonly string[]>) => {
    const missing = FileSystem.makeNoop({});
    return FileSystem.makeNoop({
        readDirectory: (folder) => Record.get(directories, folder).pipe(Option.match({ onSome: (entries) => Effect.succeed([...entries]), onNone: () => missing.readDirectory(folder) })),
        exists: (file) => Effect.succeed(Record.has(directories, file)),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(findUxpLogs, () => {
    it.effect.each([
        { versionFolder: '27.11', expected: 'Adobe Photoshop/27.11' },
        { versionFolder: '27.10', expected: 'Adobe Photoshop' },
    ])(
        'selects the longest whole-word folder and resolves the available version: $expected',
        Effect.fnUntraced(function* ({ versionFolder, expected }) {
            const directories = { [LOGS]: ['Adobe', 'Photoshop', 'Adobe Photoshop', 'Adobe Photos', 'Adobe Photoshop Legacy', '---'], [join(LOGS, 'Adobe Photoshop')]: [versionFolder], [join(LOGS, 'Adobe Photoshop', versionFolder)]: [] };
            const found = yield* findUxpLogs({ name: 'Adobe Photoshop 2026', version: Option.some('27.11.3') }).pipe(Effect.provideService(FileSystem.FileSystem, filesystem(directories)), Effect.provideService(UxpPackage.Machine, MACHINE));
            assert.deepStrictEqual(found, [{ url: pathToFileURL(join(LOGS, expected)), glob: 'UXPLogs_*.log' }]);
        }),
    );

    it.effect.each([
        { partition: 'missing log directory', directories: {} },
        { partition: 'no whole-word match', directories: { [LOGS]: ['Photoshop', 'Adobe AfterEffects', '---'] } },
    ])(
        'returns no glob for $partition',
        Effect.fnUntraced(function* ({ directories }) {
            const found = yield* findUxpLogs({ name: 'AdobeIllustrator', version: Option.some('29.2.0') }).pipe(Effect.provideService(FileSystem.FileSystem, filesystem(directories)), Effect.provideService(UxpPackage.Machine, MACHINE));
            assert.deepStrictEqual(found, []);
        }),
    );
});
