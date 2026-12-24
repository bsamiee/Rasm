import { posix } from 'node:path';
import { normalizePath } from '@nx/devkit';
import { install as deliver } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/package.node';
import { Array, Console, Effect, FileSystem, Option, Path, Schema } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const install = executor(
    Schema.Struct({ platform: Schema.optionalKey(NxWorkspace.Platform.annotate({ description: 'System whose Adobe folders receive the plugin, defaulting to the running one' })) }).annotate({
        description: 'Installs the unpacked Adobe UXP plugin, reconciles its per-user PluginsInfo entries, and removes earlier copies',
    }),
    function* ({ platform }, { root, project, sources }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const files = (yield* sources).map(normalizePath);
        const found = yield* Effect.filterMapEffect(
            files.filter((file) => posix.basename(file) === UxpManifest.file),
            (file) =>
                NxWorkspace.decodeFile(UxpManifest.Package, file, { root }).pipe(
                    Effect.map((manifest) => ({ manifest, folder: posix.dirname(file) })),
                    Effect.result,
                ),
            { concurrency: 'unbounded' },
        ).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: UxpManifest.file }, project.name)));
        yield* Effect.forEach(
            found,
            Effect.fnUntraced(function* ({ manifest, folder }) {
                const entries = files.flatMap((source) => Option.firstSomeOf([Option.liftPredicate(posix.relative(folder, source), NxWorkspace.isContained), Option.fromNullishOr(/(?<=^|\/)[^\/]*\.uxpaddon(?=\/|$).*/v.exec(source)?.[0])]).pipe(Option.product(Option.some(path.join(root, source))), Option.toArray));
                const [{ target, registries, earlier }, payload, staged] = yield* Effect.all([UxpPackage.planInstall(manifest).pipe(Effect.updateService(UxpPackage.Machine, (machine) => ({ ...machine, ...(platform !== undefined && { platform }) }))), deliver.stage(entries), fs.makeTempDirectoryScoped()]);
                const written = registries.map(({ file, text }) => ({ text, move: [path.join(staged, path.basename(file)), file] as const }));
                yield* Effect.forEach(written, ({ text, move: [staging] }) => fs.writeFileString(staging, text), { concurrency: 'unbounded', discard: true });
                yield* deliver([[payload, target], ...written.map(({ move }) => move)]);
                yield* Effect.forEach(earlier, (at) => fs.remove(at, { recursive: true, force: true }), { concurrency: 'unbounded', discard: true });
                yield* Console.log(`installed: ${path.join(root, folder)} -> ${target}`);
            }, Effect.scoped),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
