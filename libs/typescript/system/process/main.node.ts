import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer, type NodeServices } from '@effect/platform-node/NodeServices';
import { Cause, ConfigProvider, Context, Effect, Exit, Runtime } from 'effect';
import { nodeConfigProvider } from '#/config-provider.node';

// --- [OPERATIONS] ----------------------------------------------------------------------

const main =
    ({ disableErrorReporting, teardown = shutdown, ...settings }: Parameters<typeof nodeConfigProvider>[0] & Parameters<typeof runMain>[1] = {}) =>
    <A, E>(program: Effect.Effect<A, E, NodeServices>) =>
        program.pipe(Effect.provideService(ConfigProvider.ConfigProvider, nodeConfigProvider(settings)), Effect.provide(layer), runMain({ disableErrorReporting, teardown }));

const shutdown: Runtime.Teardown = (exit, onExit) => (Exit.isFailure(exit) && Cause.hasInterruptsOnly(exit.cause) && Context.getOrUndefined(Cause.annotations(exit.cause), Runtime.InterruptExitCode) === undefined ? onExit(0) : Runtime.defaultTeardown(exit, onExit));

// --- [EXPORTS] -------------------------------------------------------------------------

export { main };
