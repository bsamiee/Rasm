import { once } from 'node:events';
import { posix } from 'node:path';
import process from 'node:process';
import { normalizePath } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { UxpManifest } from '@rasm/uxp/manifest';
import { serve as serveUxp } from '@rasm/uxp/serve.node';
import { Array, Effect, FileSystem, Path, Schema } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const serve = executor(Schema.Struct({}).annotate({ description: 'Serves an unpacked Adobe UXP plugin build to running Adobe hosts through UXP Developer Tools, reloading on manifest updates and unloading at exit' }), function* (_options, { root, project, sources }) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const folders = yield* Effect.filterMapEffect(
        (yield* sources).map(normalizePath).filter((file) => posix.basename(file) === UxpManifest.file),
        (file) => fs.readFileString(path.join(root, file)).pipe(Effect.flatMap(NxWorkspace.decode(UxpManifest.Package, file)), Effect.as(path.join(root, posix.dirname(file))), Effect.result),
        { concurrency: 'unbounded' },
    ).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: UxpManifest.file }, project.name)));
    yield* Effect.raceAllFirst([Effect.forEach(folders, serveUxp, { concurrency: 'unbounded', discard: true }), ...['SIGINT', 'SIGTERM'].map((signalName) => Effect.promise((signal) => once(process, signalName, { signal })))]);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
