import { install as deliver } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { UxpPackage } from '@rasm/uxp/package.node';
import { Console, Effect, FileSystem, Option, Path, Schema } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const install = executor(Schema.Struct({}).annotate({ description: 'Installs the unpacked Adobe UXP plugin, reconciles its per-user PluginsInfo entries, and removes earlier copies' }), function* (_options, { root, sources }) {
    const [fs, path, held] = yield* Effect.all([FileSystem.FileSystem, Path.Path, sources]);
    const files = held.map((file) => path.join(root, file));
    yield* Effect.forEach(
        yield* UxpPackage.readUnpacked(files),
        Effect.fnUntraced(function* ({ manifest, folder }) {
            const entries = files.flatMap((file) =>
                Option.firstSomeOf([Option.liftPredicate(path.relative(folder, file), NxWorkspace.isContained), Option.fromNullishOr(/(?<=^|\/)[^\/]*\.uxpaddon(?=\/|$).*/v.exec(file)?.[0])]).pipe(
                    Option.map((entry) => [entry, file] as const),
                    Option.toArray,
                ),
            );
            const [{ target, registries, earlier }, payload, staged] = yield* Effect.all([UxpPackage.planInstall(manifest), deliver.stage(entries), fs.makeTempDirectoryScoped()]);
            const written = registries.map(({ file, text }) => ({ text, move: [path.join(staged, path.basename(file)), file] as const }));
            yield* Effect.forEach(written, ({ text, move: [staging] }) => fs.writeFileString(staging, text), { concurrency: 'unbounded', discard: true });
            yield* deliver([[payload, target], ...written.map(({ move }) => move), ...earlier.map((at) => [undefined, at] as const)]);
            yield* Console.log(`installed: ${folder} -> ${target}`);
        }),
        { discard: true },
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
