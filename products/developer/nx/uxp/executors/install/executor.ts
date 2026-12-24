import { posix } from 'node:path';
import type { ProjectGraphProjectNode } from '@nx/devkit';
import { install as deliver } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/package.node';
import { Array, type Cause, Console, Effect, FileSystem, Option, Path, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const unpacked = Effect.fnUntraced(function* ({ root, project, sources }: { readonly root: string; readonly project: ProjectGraphProjectNode; readonly sources: Effect.Effect<readonly string[], Cause.NoSuchElementError> }) {
    const files = yield* sources;
    const plugins = yield* Effect.filterMapEffect(
        files.filter((file) => posix.basename(file) === UxpManifest.file),
        (file) =>
            NxWorkspace.decodeFile(UxpManifest.Package, file, { root }).pipe(
                Effect.map((manifest) => ({ manifest, folder: posix.dirname(file) })),
                Effect.result,
            ),
        { concurrency: 'unbounded' },
    ).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: UxpManifest.file }, project.name)));
    return { files, plugins };
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const install = Object.assign(
    executor(Schema.Struct({}).annotate({ description: 'Installs the unpacked Adobe UXP plugin, reconciles its per-user PluginsInfo entries, and removes earlier copies' }), function* (_options, context) {
        const [fs, path, { files, plugins }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, unpacked(context)]);
        yield* Effect.forEach(
            plugins,
            Effect.fnUntraced(function* ({ manifest, folder }) {
                const entries = files.flatMap((source) =>
                    Option.firstSomeOf([Option.liftPredicate(posix.relative(folder, source), NxWorkspace.isContained), Option.fromNullishOr(/(?<=^|\/)[^\/]*\.uxpaddon(?=\/|$).*/v.exec(source)?.[0])]).pipe(Option.product(Option.some(path.join(context.root, source))), Option.toArray),
                );
                const [{ target, registries, earlier }, payload, staged] = yield* Effect.all([UxpPackage.planInstall(manifest), deliver.stage(entries), fs.makeTempDirectoryScoped()]);
                const written = registries.map(({ file, text }) => ({ text, move: [path.join(staged, path.basename(file)), file] as const }));
                yield* Effect.forEach(written, ({ text, move: [staging] }) => fs.writeFileString(staging, text), { concurrency: 'unbounded', discard: true });
                yield* deliver([[payload, target], ...written.map(({ move }) => move), ...earlier.map((at) => [undefined, at] as const)]);
                yield* Console.log(`installed: ${path.join(context.root, folder)} -> ${target}`);
            }),
            { discard: true },
        );
    }),
    { unpacked },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
