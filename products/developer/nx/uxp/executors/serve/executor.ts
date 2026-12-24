import { once } from 'node:events';
import { join, posix } from 'node:path';
import process from 'node:process';
import { normalizePath } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { UxpManifest } from '@rasm/uxp/manifest';
import { serve as serveUxp } from '@rasm/uxp/serve.node';
import { Array, Effect, Schema } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const serve = executor(Schema.Struct({}).annotate({ description: 'Serves an unpacked Adobe UXP plugin build to running Adobe hosts through UXP Developer Tools, reloading on manifest updates and unloading at exit' }), function* (_options, { root, project, sources }) {
    const folders = yield* Effect.filterMapEffect(
        (yield* sources).map(normalizePath).filter((file) => posix.basename(file) === UxpManifest.file),
        (file) => NxWorkspace.decodeFile(UxpManifest.Package, file, { root }).pipe(Effect.as(join(root, posix.dirname(file))), Effect.result),
        { concurrency: 'unbounded' },
    ).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: UxpManifest.file }, project.name)));
    yield* Effect.raceAllFirst([Effect.forEach(folders, serveUxp, { concurrency: 'unbounded', discard: true }), ...['SIGINT', 'SIGTERM'].map((signalName) => Effect.promise((signal) => once(process, signalName, { signal })))]);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
