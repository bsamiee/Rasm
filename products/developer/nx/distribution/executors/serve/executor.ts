import { executor } from '@rasm/nx/runtime';
import { Array, Cause, Effect, Schema } from 'effect';
import { built } from '#/host-packages';

// --- [MODELS] --------------------------------------------------------------------------

const Serve = Schema.Struct({
    answerTimeout: Schema.DurationFromString.pipe(Schema.annotateEncoded({ description: "Longest wait for a host's answer to each request the development server sends it, as a number and a unit", default: '5 seconds' })),
    reloadDebounce: Schema.DurationFromString.pipe(Schema.annotateEncoded({ description: "Quiet time after the build's last write before the development server reloads it in each host, as a number and a unit", default: '1 second' })),
}).annotate({
    title: 'Serve',
    description: "Serves what the project's build wrote to the running hosts that load it, through the development server its host row names, until the run ends",
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Serve, function* (options, context, node) {
    const { project, outputs, folders } = yield* built(context, node, []);
    const served = folders.flatMap((found) => Array.fromNullishOr(found.host.serve).map((serve) => ({ found, serve })));
    const stopped = Effect.callback<void>((resume) => {
        const stop = () => resume(Effect.void);
        process.once('SIGINT', stop).once('SIGTERM', stop);
        return Effect.sync(() => {
            process.off('SIGINT', stop).off('SIGTERM', stop);
        });
    });
    yield* Array.match(served, {
        onEmpty: () => new Cause.UnknownError(outputs, `${project}: build wrote nothing a host serves under ${outputs.join(', ')}`),
        onNonEmpty: (all) =>
            Effect.raceFirst(
                Effect.forEach(all, ({ found, serve }) => serve.run(found, options), { concurrency: 'unbounded', discard: true }),
                stopped,
            ),
    });
    return { success: true };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Serve };
