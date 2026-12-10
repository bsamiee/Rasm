import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { PreferencesFolder } from '@rasm/adobe-installation/preferences-folder';
import { Effect, FileSystem, Option, Path } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RELEASE = 'Adobe Sketch [Lab] 31.0 Settings/en_US/Beta/.runConfig';
const BETA = 'Adobe Sketch [Lab] 31.1 Beta Settings/en_US/Beta/.runConfig';
const BUNDLE_BETA = 'Adobe Paint [Lab] (Beta) 31.1 Beta Settings/en_US/Beta/.runConfig';
const WRITTEN = [RELEASE, BETA, BUNDLE_BETA, 'Adobe Sketch L 31.0 Settings/en_US/Beta/.runConfig'];

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('PreferencesFolder.findFiles', () => {
    it.effect.each([
        { bundle: 'Adobe Sketch [Lab]', channel: Option.some('beta' as const), expected: [BETA] },
        { bundle: 'Adobe Sketch [Lab]', channel: Option.some('release' as const), expected: [RELEASE] },
        { bundle: 'Adobe Sketch [Lab]', channel: Option.none(), expected: [RELEASE] },
        { bundle: 'Adobe Paint [Lab] (Beta)', channel: Option.none(), expected: [BUNDLE_BETA] },
        { bundle: 'Adobe Drawing', channel: Option.some('beta' as const), expected: [] },
    ])(
        'finds settings under $bundle for $channel without treating a nested Beta as a channel',
        Effect.fnUntraced(function* ({ bundle, channel, expected }) {
            const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const folder = yield* files.makeTempDirectoryScoped();
            yield* Effect.forEach(WRITTEN, (file) => Effect.andThen(files.makeDirectory(path.dirname(path.join(folder, file)), { recursive: true }), files.writeFileString(path.join(folder, file), '{}')), { discard: true });
            const listed = yield* Effect.provideService(PreferencesFolder.findFiles({ url: pathToFileURL(`/Applications/${bundle}.app/`), channel }, '**/.runConfig'), PreferencesFolder, folder);
            assert.deepStrictEqual(
                listed.map((file) => path.relative(folder, file)),
                expected,
            );
        }, Effect.provide(layer)),
    );
});
