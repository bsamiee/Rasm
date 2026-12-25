import type { On } from 'claude-code';
import { Effect } from 'effect';
import { runHook } from '#/hooks/run';
import type { Mod } from '#/mod';
import { DetachedProcesses } from '#/session/detached-processes';

// --- [COMPOSITION] ---------------------------------------------------------------------

function superviseProcesses<A, S>(on: On, mod: Mod<A | DetachedProcesses, S>): void {
    on('session.start', {}, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.tap(
                proceed(e),
                Effect.ignore(
                    DetachedProcesses.use(({ reconcile }) => reconcile),
                    { log: 'Warn', message: 'ending orphaned processes failed' },
                ),
            ),
        ),
    );
    on('session.end', {}, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.andThen(
                Effect.ignore(
                    DetachedProcesses.use(({ stopSession }) => stopSession),
                    { log: 'Warn', message: 'ending processes failed' },
                ),
                proceed(e),
            ),
        ),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { superviseProcesses };
