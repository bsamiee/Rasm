import { executor } from '@rasm/nx/executor';
import { install } from '@rasm/nx/install';
import { UxpPackage } from '@rasm/uxp/packaging';
import { Console, Effect, FileSystem, Path, Schema } from 'effect';
import { Manifest } from '#/manifest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const installUxp = executor(
    Schema.Struct({}).annotate({
        description: 'Installs an unpacked Adobe UXP plugin build into the per-user UXP folder and PluginsInfo registry, replacing earlier folders and CEP extensions',
    }),
    function* (_options, context) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        yield* Effect.forEach(
            yield* Manifest.locate(context),
            Effect.fnUntraced(function* ({ manifest, folder, entries }) {
                const [{ target, registries, earlier }, staged] = yield* Effect.all([UxpPackage.planInstall(manifest), fs.makeTempDirectoryScoped()]);
                const written = yield* Effect.forEach(
                    registries,
                    ({ file, text }) =>
                        fs.makeTempFileScoped().pipe(
                            Effect.tap((staging) => fs.writeFileString(staging, text)),
                            Effect.map((staging) => [staging, file] as const),
                        ),
                    { concurrency: 'unbounded' },
                );
                yield* Effect.forEach(entries, ([relative, source]) => Effect.andThen(fs.makeDirectory(path.dirname(path.join(staged, relative)), { recursive: true }), fs.copyFile(source, path.join(staged, relative))), { concurrency: 'unbounded', discard: true });
                yield* install([[staged, target], ...written]);
                yield* Effect.forEach(earlier, (at) => fs.remove(at, { recursive: true, force: true }), { concurrency: 'unbounded', discard: true });
                yield* Console.log(`installed: ${folder} -> ${target}`);
            }, Effect.scoped),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installUxp };
