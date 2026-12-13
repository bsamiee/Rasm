import { executor } from '@rasm/nx/executor';
import { Console, Effect, FileSystem, Path, Schema } from 'effect';
import { locateManifests } from '#/locate-manifests';

// --- [COMPOSITION] ---------------------------------------------------------------------

const install = executor(
    Schema.Struct({}).annotate({
        description: 'Installs the unpacked Adobe UXP plugin, reconciles its per-user PluginsInfo entries, and removes earlier copies',
    }),
    function* (_options, context) {
        const [fs, path, delivery, { UxpPackage }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Effect.promise(() => import('@rasm/nx/delivery/install')), Effect.promise(() => import('@rasm/uxp/package.node'))]);
        yield* Effect.forEach(
            yield* locateManifests(context),
            Effect.fnUntraced(function* ({ manifest, folder, entries }) {
                const [{ target, registries, earlier }, staged] = yield* Effect.all([UxpPackage.planInstall(manifest), fs.makeTempDirectoryScoped()]);
                const packageName = path.basename(target);
                const payload = path.join(staged, packageName);
                yield* fs.makeDirectory(payload);
                const written = yield* Effect.forEach(
                    registries,
                    ({ file, text }) => {
                        const staging = path.join(staged, path.basename(file));
                        return fs.writeFileString(staging, text).pipe(Effect.as([staging, file] as const));
                    },
                    { concurrency: 'unbounded' },
                );
                yield* delivery.install(
                    [[payload, target], ...written],
                    Effect.fnUntraced(function* (destination) {
                        const copies = entries.map(([relative, source]) => [source, path.join(destination, relative)] as const);
                        yield* path.basename(destination) === packageName
                            ? Effect.forEach(new Set(copies.map(([, file]) => path.dirname(file))), (parent) => fs.makeDirectory(parent, { recursive: true }), { concurrency: 'unbounded', discard: true }).pipe(
                                  Effect.andThen(Effect.forEach(copies, ([source, file]) => fs.copyFile(source, file), { concurrency: 'unbounded', discard: true })),
                              )
                            : Effect.void;
                    }),
                );
                yield* Effect.forEach(earlier, (at) => fs.remove(at, { recursive: true, force: true }), { concurrency: 'unbounded', discard: true });
                yield* Console.log(`installed: ${folder} -> ${target}`);
            }, Effect.scoped),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
