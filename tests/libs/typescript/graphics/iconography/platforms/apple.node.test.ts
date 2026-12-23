import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { IconComposer } from '@rasm/iconography/platforms/apple';
import { AppleIcons } from '@rasm/iconography/platforms/apple.node';
import { Effect, FileSystem, Path, Record } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('AppleIcons', (suite) => {
    suite.effect(
        'returns the files of the document IconComposer builds from the master of a folder',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const iconsDir = yield* fs.makeTempDirectoryScoped();
            yield* fs.writeFileString(path.join(iconsDir, 'mark-24.svg'), '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><rect x="4" y="4" width="16" height="16"/></svg>');

            const { assets } = yield* AppleIcons.files({ iconsDir, stem: 'mark', extent: 512, stroke: 0.08 }).pipe(Effect.flatMap(IconComposer.decode));
            assert.deepStrictEqual(Record.keys(assets), ['mark.svg']);
        }),
    );
});
