import { relative, resolve } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Console, Effect, Schema, Struct } from 'effect';
import { Clangd } from '#/clangd';
import { ContentStore } from '#/content-store';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const clangdExecutor = executor(
    Schema.Struct({}).annotate({ description: 'Prints every finding clangd shows in an editor, hints included, for C, C++ and Objective-C files whose content or includes changed, and refuses any. Workspace-relative files or folders after the target select the files below them' }),
    function* ({ __unparsed__: words }, { root }) {
        const named = words.map((word) => relative(root, resolve(root, word)));
        const { files, diagnose: read } = yield* Clangd(root);
        const chosen = named.length === 0 ? files : files.filter((file) => named.some((at) => NxWorkspace.isContained(relative(at, file))));
        const told = yield* Effect.forEach(chosen, read, { concurrency: ContentStore.places });
        yield* Console.log(`${chosen.length} files covered: ${told.filter(({ reused }) => !reused).length} read, ${told.filter(Struct.get('reused')).length} unchanged`);
        yield* Array.match(
            told.map(Struct.get('text')).filter((text) => text !== ''),
            { onEmpty: () => Effect.void, onNonEmpty: (findings) => NxError.of({ _tag: 'Refused', findings }, 'clangd') },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { clangdExecutor };
