import { relative, resolve } from 'node:path';
import { CompilerCache } from '@rasm/compilation/compiler-cache';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Console, Effect, Number, Schema, Struct } from 'effect';
import { Clangd } from '#/clangd';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const clangdExecutor = executor(
    Schema.Struct({ database: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Compilation database produced by the configured lint preset' }) }).annotate({
        description: 'Reports clangd diagnostics, including hints, for C, C++ and Objective-C inputs. Workspace-relative paths select the files below them',
    }),
    function* ({ __unparsed__: words, database }, { root, parallel }) {
        const { files, diagnose } = yield* Clangd(root, database);
        const matches = yield* Effect.validate(Array.dedupe(words), (word) => {
            const path = relative(root, resolve(root, word));
            return Array.match(
                files.filter((file) => NxWorkspace.isContained(path) && NxWorkspace.isContained(relative(path, file))),
                { onEmpty: () => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'no clangd inputs match this path' }, word)), onNonEmpty: Effect.succeed },
            );
        });
        const chosen = Array.match(matches, { onEmpty: () => files, onNonEmpty: (groups) => Array.dedupe(groups.flat()) });
        const told = yield* Effect.forEach(chosen, diagnose, { concurrency: Number.min(parallel, CompilerCache.concurrency) });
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
