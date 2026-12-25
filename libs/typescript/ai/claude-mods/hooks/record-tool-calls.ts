import type { On } from 'claude-code';
import { Effect } from 'effect';
import { runHook } from '#/hooks/run';
import type { Mod } from '#/mod';
import { ToolCalls } from '#/session/tool-calls';

// --- [COMPOSITION] ---------------------------------------------------------------------

const recordToolCalls = <A, S>(on: On, mod: Mod<A | ToolCalls, S>): void => {
    on('tool.call', {}, ($, e, next) => (next.origin.plugin === $.plugin.name ? next(e) : runHook($, mod, next, (proceed) => ToolCalls.use(({ track }) => track(e, proceed(e))))));
    on('prompt.submit', { origin: { kind: 'task-notification' } }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.andThen(
                ToolCalls.use(({ endBackground }) => endBackground(e.text)),
                proceed(e),
            ),
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { recordToolCalls };
