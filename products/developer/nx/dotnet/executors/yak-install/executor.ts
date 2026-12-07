import { platform } from 'node:process';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Cause, Console, Effect, Path, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUPPORTED_PLATFORMS = new Set<NodeJS.Platform>(['darwin', 'win32']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const installYak = executor(
    Schema.Struct({
        name: Schema.NonEmptyString.annotate({ description: 'Yak package name passed to yak uninstall before installing the built archive' }),
    }).annotate({
        description: 'Installs built Rhino Yak archives on macOS or Windows after uninstalling any earlier version',
    }),
    function* ({ name, __unparsed__: words }, { files, root }) {
        yield* SUPPORTED_PLATFORMS.has(platform) ? Effect.void : Effect.fail(new Cause.IllegalArgumentError(`Yak packages install on darwin or win32, not ${platform}`));
        const path = yield* Path.Path;
        const archives = (yield* files).filter((file) => file.toLowerCase().endsWith('.yak') && !path.basename(file).startsWith('.'));
        return yield* Array.match(archives, {
            onEmpty: () => Effect.fail(new Cause.NoSuchElementError(`No .yak archive found in dependency outputs for ${name}`)),
            onNonEmpty: (found) => run(['yak', 'uninstall', name], { cwd: root }).pipe(Effect.andThen(Effect.forEach(found, (archive) => run(['yak', 'install', path.resolve(root, archive), ...words], { cwd: root }).pipe(Effect.andThen(Console.log(`installed: ${archive}`))), { discard: true }))),
        });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installYak };
