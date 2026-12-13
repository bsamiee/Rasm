import { layer } from '@effect/platform-node/NodeServices';
import { Shell } from '@rasm/shell/shell';
import { Effect, Exit, Layer, Scope } from 'effect';
import { processor } from 'sh-syntax/sync';
import type { TestProject } from 'vitest/node';
import { Dialects } from '#/dialects';
import { oracleLayer } from '#/oracle';

// --- [COMPOSITION] ---------------------------------------------------------------------

const setup = async (project: TestProject) => {
    const scope = Scope.makeUnsafe();
    const runtimeLayer = Shell.make({ processor }).pipe(Layer.effect(Shell), Layer.provideMerge(oracleLayer), Layer.provideMerge(layer));
    const snapshot = await Effect.runPromise(Dialects.probe.pipe(Effect.provide(runtimeLayer), Scope.provide(scope)));
    project.provide('dialects', snapshot);
    return () => Effect.runPromise(Scope.close(scope, Exit.void));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { setup };
