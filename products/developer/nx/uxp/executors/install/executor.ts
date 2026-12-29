import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { UxpPackage } from '@rasm/uxp/package.node';
import { Console, Effect, FileSystem, Path, Schema } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const installExecutor = executor(Schema.Struct({}).annotate({ description: 'Installs the unpacked Adobe UXP plugin, reconciles its per-user PluginsInfo entries, and removes earlier copies' }), function* (_options, { root, sources }) {
    const [fs, path, sourceFiles] = yield* Effect.all([FileSystem.FileSystem, Path.Path, sources]);
    const files = sourceFiles.map((file) => path.join(root, file));
    yield* Effect.forEach(
        yield* UxpPackage.readUnpacked(files),
        Effect.fnUntraced(function* ({ manifest, folder }) {
            const entries = files.flatMap((file) => {
                const relative = path.relative(folder, file);
                const entry = NxWorkspace.isContained(relative) ? relative : /(?<=^|[\/\\])[^\/\\]*\.uxpaddon(?=[\/\\]|$).*/v.exec(file)?.[0];
                return entry === undefined ? [] : [[entry, file] as const];
            });
            const [{ target, registries, earlier }, payload, staged] = yield* Effect.all([UxpPackage.planInstall(manifest), install.stage(entries), fs.makeTempDirectoryScoped()]);
            const updates = yield* Effect.forEach(
                registries,
                ({ file, text }) => {
                    const staging = path.join(staged, path.basename(file));
                    return Effect.as(fs.writeFileString(staging, text), [staging, file] as const);
                },
                { concurrency: 'unbounded' },
            );
            yield* install([[payload, target], ...updates, ...earlier.map((earlierFolder) => [undefined, earlierFolder] as const)]);
            yield* Console.log(`installed: ${folder} -> ${target}`);
        }),
        { discard: true },
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { installExecutor };
