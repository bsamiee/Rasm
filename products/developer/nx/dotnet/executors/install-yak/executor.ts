import { basename, resolve } from 'node:path';
import { platform } from 'node:process';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Console, Effect, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const installYak = executor(
    Schema.Struct({
        name: Schema.NonEmptyString.annotate({ description: 'Yak package name passed to yak uninstall before installing the built archive' }),
    }).annotate({
        description: 'Installs built Rhino Yak archives on macOS or Windows after uninstalling any earlier version',
    }),
    function* ({ name, __unparsed__ }, { files, root }) {
        yield* Effect.when(new Cause.IllegalArgumentError(`Yak packages install on darwin or win32, not ${platform}`), Effect.succeed(platform !== 'darwin' && platform !== 'win32'));
        const archives = yield* files.pipe(
            Effect.map(Array.filter((file) => file.toLowerCase().endsWith('.yak') && !basename(file).startsWith('.'))),
            Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError(`No .yak archive found in dependency outputs for ${name}`)),
        );
        yield* run(['yak', 'uninstall', name], { cwd: root });
        yield* Effect.forEach(archives, (archive) => run(['yak', 'install', resolve(root, archive), ...__unparsed__], { cwd: root }).pipe(Effect.andThen(Console.log(`installed: ${archive}`))), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installYak };
