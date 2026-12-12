import { context, logs, metrics, propagation, type TracerProvider, trace } from '@opentelemetry/api';
import { Cause, type Duration, Effect, Function, Option, Predicate, Record, Result } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GLOBAL_API_KEY = Symbol.for('opentelemetry.js.api.1');

// --- [OPERATIONS] ----------------------------------------------------------------------

const readProperty = (target: object, key: PropertyKey): unknown => Object.getOwnPropertyDescriptor(target, key)?.value;

const globalApi = () => Option.liftPredicate(readProperty(globalThis, GLOBAL_API_KEY), Predicate.isObject);

const readGlobal = (key: string): unknown =>
    globalApi().pipe(
        Option.map((api) => readProperty(api, key)),
        Option.getOrUndefined,
    );

const slots = {
    trace: {
        read: () =>
            Result.liftPredicate(trace.getTracerProvider(), (provider): provider is TracerProvider & { readonly getDelegate: () => TracerProvider } => Predicate.hasProperty(provider, 'getDelegate') && Predicate.isFunction(provider.getDelegate), Function.identity).pipe(
                Result.map((proxy) => proxy.getDelegate()),
                Result.merge,
            ),
        disable: () => trace.disable(),
    },
    metrics: { read: () => metrics.getMeterProvider(), disable: () => metrics.disable() },
    logs: { read: () => logs.getLoggerProvider(), disable: () => logs.disable() },
    propagation: { read: () => readGlobal('propagation'), disable: () => propagation.disable() },
    context: { read: () => readGlobal('context'), disable: () => context.disable() },
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const OtelRuntime = {
    slots,
    readGlobal,
    writeGlobal: (key: string, value: unknown): void => {
        const api = globalApi();
        if (Option.isSome(api)) {
            Reflect.set(api.value, key, value);
        }
    },
    claim: <Sdk>(claimed: Record.ReadonlyRecord<string, (typeof slots)[keyof typeof slots]>, start: () => Sdk) => {
        const before = Record.map(claimed, (slot) => slot.read());
        const sdk = start();
        const owned = Record.filter(
            Record.map(claimed, (slot) => ({ slot, value: slot.read() })),
            ({ value }, key) => value !== undefined && value !== before[key],
        );
        return {
            sdk,
            owned,
            release: (): void => {
                Record.values(owned)
                    .filter(({ slot, value }) => slot.read() === value)
                    .forEach(({ slot }) => {
                        slot.disable();
                    });
            },
        };
    },
    shutdown: (sdk: { readonly shutdown: () => Promise<void> }, timeout: Duration.Input, subject: string) =>
        Effect.tryPromise({ try: () => sdk.shutdown(), catch: (cause) => new Cause.UnknownError(cause, `${subject} shutdown failed`) }).pipe(
            Effect.ignore({ log: 'Warn', message: `${subject} shutdown failed` }),
            Effect.interruptible,
            Effect.timeoutOrElse({ duration: timeout, orElse: () => Effect.logWarning(`${subject} shutdown timed out`) }),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { OtelRuntime };
