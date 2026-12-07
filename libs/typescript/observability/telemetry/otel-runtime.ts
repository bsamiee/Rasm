import { context, logs, metrics, propagation, type TracerProvider, trace } from '@opentelemetry/api';
import { Cause, type Duration, Effect, Function, Match, Option, Predicate, Record } from 'effect';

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

const writeGlobal = (key: string, value: unknown): void => {
    Option.match(globalApi(), {
        onNone: Function.constVoid,
        onSome: (api) => {
            Reflect.set(api, key, value);
        },
    });
};

const slots = {
    trace: {
        read: () =>
            Match.value(trace.getTracerProvider()).pipe(
                Match.when(
                    (provider): provider is TracerProvider & { readonly getDelegate: () => TracerProvider } => Predicate.hasProperty(provider, 'getDelegate') && Predicate.isFunction(provider.getDelegate),
                    (proxy) => proxy.getDelegate(),
                ),
                Match.orElse(Function.identity),
            ),
        disable: () => trace.disable(),
    },
    metrics: { read: () => metrics.getMeterProvider(), disable: () => metrics.disable() },
    logs: { read: () => logs.getLoggerProvider(), disable: () => logs.disable() },
    propagation: { read: () => readGlobal('propagation'), disable: () => propagation.disable() },
    context: { read: () => readGlobal('context'), disable: () => context.disable() },
};

const claim = <Sdk>(claimed: Record.ReadonlyRecord<string, (typeof slots)[keyof typeof slots]>, start: () => Sdk) => {
    const before = Record.map(claimed, (slot) => slot.read());
    const sdk = start();
    const owned = Record.filter(
        Record.map(claimed, (slot) => ({ slot, value: slot.read() })),
        ({ value }, key) => value !== undefined && value !== before[key],
    );
    const release = (): void => {
        Record.values(owned)
            .filter(({ slot, value }) => slot.read() === value)
            .forEach(({ slot }) => {
                slot.disable();
            });
    };
    return { sdk, owned, release };
};

const shutdown = (sdk: { readonly shutdown: () => Promise<void> }, timeout: Duration.Input, subject: string) =>
    Effect.tryPromise({ try: () => sdk.shutdown(), catch: (cause) => new Cause.UnknownError(cause, `${subject} shutdown failed`) }).pipe(
        Effect.ignore({ log: 'Warn', message: `${subject} shutdown failed` }),
        Effect.interruptible,
        Effect.timeoutOrElse({ duration: timeout, orElse: () => Effect.logWarning(`${subject} shutdown timed out`) }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const OtelRuntime = { slots, readGlobal, writeGlobal, claim, shutdown } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { OtelRuntime };
