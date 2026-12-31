import { Effect, type Scope } from 'effect';
import { localize } from '#/localize';

// --- [OPERATIONS] ----------------------------------------------------------------------

const runPage = <A, E>(program: Effect.Effect<A, E, Scope.Scope>) => {
    document.title = browser.runtime.getManifest().name;
    localize(document.documentElement);
    return Effect.runFork(Effect.scoped(program));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runPage };
