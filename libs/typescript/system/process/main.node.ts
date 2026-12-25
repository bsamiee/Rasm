import { homedir } from 'node:os';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Array, Cause, ConfigProvider, Effect, Exit, type Layer, Option, Runtime, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Settings {
    readonly name?: string | undefined;
    readonly preferences?: readonly ConfigProvider.ConfigProvider[] | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const configProvider = ({ name, preferences = [] }: Settings = {}) =>
    Array.reduceRight(
        [...Array.fromNullishOr(name).map((prefix) => ConfigProvider.fromEnv().pipe(ConfigProvider.nested(prefix), ConfigProvider.constantCase)), ...preferences, ConfigProvider.constantCase(ConfigProvider.fromEnv()), ConfigProvider.fromEnv()],
        ConfigProvider.fromUnknown(Struct.Record(['HOME', 'USERPROFILE'], homedir())),
        (fallback, provider) => ConfigProvider.orElse(provider, fallback),
    );

const main = Object.assign(
    (settings?: Settings) =>
        <A, E>(program: Effect.Effect<A, E, Layer.Success<typeof layer>>) => {
            program.pipe(Effect.provideService(ConfigProvider.ConfigProvider, configProvider(settings)), Effect.provide(layer), runMain({ teardown: (exit, onExit) => (exit.pipe(Exit.getCause, Option.exists(Cause.hasInterruptsOnly)) ? onExit(0) : Runtime.defaultTeardown(exit, onExit)) }));
        },
    { configProvider },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { main };
