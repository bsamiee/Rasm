import { dirname, join, posix } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Array, Cause, Console, Effect, FileSystem, Schema } from 'effect';
import { DevTools } from '#/devtools';
import { Manifest } from '#/manifest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const install = executor(
    Schema.Struct({}).annotate({
        description: 'Loads the unpacked Chrome extension build into the running Chrome through chrome-devtools',
    }),
    function* (_options, { files, project, root, targetName = 'install' }) {
        const fs = yield* FileSystem.FileSystem;
        const { candidates, source } = Array.match(yield* files, {
            onEmpty: () => ({ candidates: [join(root, project.data.root, Manifest.file)], source: 'its folder holds' }),
            onNonEmpty: (written) => ({ candidates: written.filter((file) => posix.basename(file) === Manifest.file).map((file) => join(root, file)), source: 'its builds wrote' }),
        });
        const folders = yield* Effect.filterMapEffect(candidates, (file) =>
            fs.readFileString(file).pipe(
                Effect.flatMap((text) => Manifest.decode(text, file)),
                Effect.as(dirname(file)),
                Effect.result,
            ),
        ).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError(`${project.name}:${targetName} finds no ${Manifest.file} it takes in what ${source}`)));
        const canonical = yield* Effect.forEach(folders, fs.realPath, { concurrency: 'unbounded' });
        yield* DevTools.connect;
        yield* Effect.forEach(Array.dedupe(canonical), (folder) => DevTools.invoke('install_extension', folder).pipe(Effect.andThen(Console.log(`installed: ${folder} through chrome-devtools install_extension`))), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
