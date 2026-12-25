import { join } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { UxpPackage } from '@rasm/uxp/package.node';
import { serveUxp } from '@rasm/uxp/serve.node';
import { Effect, Schema } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const serveExecutor = executor(Schema.Struct({}).annotate({ description: 'Serves an unpacked Adobe UXP plugin build to running Adobe hosts through UXP Developer Tools, reloading on manifest updates and unloading at exit' }), function* (_options, { root, sources }) {
    const plugins = yield* UxpPackage.readUnpacked((yield* sources).map((file) => join(root, file)));
    yield* Effect.forEach(plugins, ({ folder }) => serveUxp(folder), { concurrency: 'unbounded', discard: true });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { serveExecutor };
