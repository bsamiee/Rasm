import { executor } from '@rasm/nx/executor';
import { Console, Effect, FileSystem, Path, Schema } from 'effect';
import { locateManifests } from '#/locate-manifests';

// --- [COMPOSITION] ---------------------------------------------------------------------

const install = executor(
    Schema.Struct({}).annotate({
        description: 'Installs an unpacked Adobe UXP plugin build into the per-user UXP folder and PluginsInfo registry, replacing earlier folders and CEP extensions',
    }),
    function* (_options, context) {
        const [fs, path, delivery, { UxpPackage }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Effect.promise(() => import('@rasm/nx/delivery/install')), Effect.promise(() => import('@rasm/uxp/package.node'))]);
        yield* Effect.forEach(
            yield* locateManifests(context),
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
                yield* delivery.install([[staged, target], ...written]);
                yield* Effect.forEach(earlier, (at) => fs.remove(at, { recursive: true, force: true }), { concurrency: 'unbounded', discard: true });
                yield* Console.log(`installed: ${folder} -> ${target}`);
            }, Effect.scoped),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
