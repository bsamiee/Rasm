import type { Engine } from 'claude-code/testing';
import { Effect, type Schema } from 'effect';
import { evaluate } from '#/sample-plugin/evaluate';

// --- [OPERATIONS] ----------------------------------------------------------------------

const operate = ($: Engine, operation: string, ...args: readonly Schema.Json[]) =>
    Effect.runPromise(
        evaluate((call) =>
            Effect.map(
                Effect.promise(() => $.command.run({ command: 'evaluate', args: call, origin: { kind: 'composer' }, presentation: { isFullscreen: false, columns: 80 } })),
                ({ text = '' }) => text,
            ),
        )(operation, ...args),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { operate };
