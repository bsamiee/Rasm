import type { TracerProvider } from '@opentelemetry/api';
import { Cause, type Duration, Effect, Function, Predicate } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GLOBAL_API_KEY = Symbol.for('opentelemetry.js.api.1');

// --- [OPERATIONS] ----------------------------------------------------------------------

const readProperty = (target: object, key: PropertyKey): unknown => Object.getOwnPropertyDescriptor(target, key)?.value;

const readGlobal = (key: string): unknown => {
    const api = readProperty(globalThis, GLOBAL_API_KEY);
    return Predicate.isObject(api) ? readProperty(api, key) : undefined;
};

const hasDelegate = (provider: TracerProvider): provider is TracerProvider & { readonly getDelegate: () => TracerProvider } => Predicate.hasProperty(provider, 'getDelegate') && Predicate.isFunction(provider.getDelegate);

const unwrapTracerProvider = (provider: TracerProvider) => (hasDelegate(provider) ? provider.getDelegate() : provider);

const shutdown = <Sdk extends { readonly invalidConfig?: boolean; readonly shutdown: () => Promise<void> }>(sdk: Sdk, timeout: Duration.Input, message: string, cleanup: (sdk: Sdk) => void = Function.constVoid, timeoutWarning?: string) =>
    sdk.invalidConfig === true
        ? Effect.void
        : Effect.tryPromise({
              try: () => sdk.shutdown(),
              catch: (cause) => new Cause.UnknownError(cause, message),
          }).pipe(
              Effect.ignore({ log: 'Warn', message }),
              Effect.interruptible,
              Effect.timeoutOrElse({
                  duration: timeout,
                  orElse: () => (timeoutWarning === undefined ? Effect.void : Effect.logWarning(timeoutWarning)),
              }),
              Effect.ensuring(Effect.sync(() => cleanup(sdk))),
          );

// --- [COMPOSITION] ---------------------------------------------------------------------

const OtelRuntime = {
    GLOBAL_API_KEY,
    readProperty,
    readGlobal,
    hasDelegate,
    unwrapTracerProvider,
    shutdown,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { OtelRuntime };
