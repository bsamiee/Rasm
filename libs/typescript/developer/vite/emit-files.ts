import { join, posix } from 'node:path';
import { Effect, FileSystem, PathFilter } from 'effect';
import type { Rolldown } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const emitFiles = Effect.fnUntraced(function* (context: Pick<Rolldown.PluginContext, 'emitFile'>, { root, include, dest = '' }: { readonly root: string; readonly include: Iterable<string | PathFilter.Rule>; readonly dest?: string | undefined }) {
    const fs = yield* FileSystem.FileSystem;
    const files = yield* fs.glob(PathFilter.select([...include, PathFilter.exclude('**', { directoryOnly: true, subtree: 'self' })]), { root });
    return yield* Effect.forEach(
        files,
        (file) =>
            fs.readFile(join(root, file)).pipe(
                Effect.map((source) => ({ type: 'asset', fileName: posix.join(dest, file), originalFileName: join(root, file), source }) satisfies Rolldown.EmittedAsset),
                Effect.tap((asset) => Effect.sync(() => context.emitFile(asset))),
            ),
        { concurrency: 'unbounded' },
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { emitFiles };
