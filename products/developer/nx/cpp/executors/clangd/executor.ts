import { posix, resolve } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Console, Effect, FileSystem, Schema, Struct } from 'effect';
import { Clangd } from '#/clangd';

// --- [COMPOSITION] ---------------------------------------------------------------------

const clangdExecutor = executor(
    Schema.Struct({ database: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Compilation database produced by the configured lint preset' }) }).annotate({
        description: 'Reports clangd diagnostics, including hints, for C, C++ and Objective-C inputs. Workspace-relative paths select the files below them',
    }),
    function* ({ __unparsed__: words, database }, { root, parallel }) {
        const { files, diagnose } = yield* Clangd(root, parallel, database);
        const fs = yield* FileSystem.FileSystem;
        const workspace = yield* Effect.cached(fs.realPath(root));
        const inputs = new Set(files);
        const matches = yield* Effect.validate(Array.dedupe(words), (word) => {
            const absolute = resolve(root, word);
            const path = NxWorkspace.relativize(root, absolute);
            const refused = () => NxError.of({ _tag: 'Refused', detail: 'no clangd inputs match this path' }, word);
            const target = NxWorkspace.isContained(path) ? fs.realPath(absolute).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.fail(refused()))) : Effect.fail(refused());
            const linked = Effect.all([workspace, target]).pipe(
                Effect.map(([base, real]) => NxWorkspace.relativize(base, real)),
                Effect.filterOrFail(NxWorkspace.isContained, refused),
                Effect.map((source) =>
                    files.flatMap((file) => {
                        const suffix = posix.relative(source, file);
                        return NxWorkspace.isContained(suffix) ? [posix.join(path, suffix)] : [];
                    }),
                ),
                Effect.filterOrFail(Array.isArrayNonEmpty, refused),
            );
            return inputs.has(path) ? Effect.succeed([path]) : linked;
        });
        const chosen = Array.match(matches, { onEmpty: () => files, onNonEmpty: (groups) => Array.dedupe(groups.flat()) });
        const told = yield* Effect.forEach(chosen, diagnose, { concurrency: parallel });
        const reused = told.filter(Struct.get('reused')).length;
        yield* Console.log(`${chosen.length} files covered: ${chosen.length - reused} read, ${reused} unchanged`);
        yield* Array.match(
            told.map(Struct.get('text')).filter((text) => text !== ''),
            { onEmpty: () => Effect.void, onNonEmpty: (findings) => NxError.of({ _tag: 'Refused', findings }, 'clangd') },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { clangdExecutor };
