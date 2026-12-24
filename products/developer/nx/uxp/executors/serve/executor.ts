import { join } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { serve as serveUxp } from '@rasm/uxp/serve.node';
import { Effect, Schema } from 'effect';
import { install } from '#/executors/install/executor';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const serve = executor(Schema.Struct({}).annotate({ description: 'Serves an unpacked Adobe UXP plugin build to running Adobe hosts through UXP Developer Tools, reloading on manifest updates and unloading at exit' }), function* (_options, context) {
    const { plugins } = yield* install.unpacked(context);
    yield* Effect.forEach(plugins, ({ folder }) => serveUxp(join(context.root, folder)), { concurrency: 'unbounded', discard: true });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
