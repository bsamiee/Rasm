import { ATTR_ERROR_TYPE, ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, type Context, DateTime, Duration, Effect, Exit, Function, type Layer, Metric, Option, Predicate, type Schema, type Scope, type Types } from 'effect';
import { type CryptoError, Digest } from 'effect/crypto';
import { Headers, HttpEffect, type HttpMiddleware, HttpRouter, type HttpServerError, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { PersistedQueue, Persistence } from 'effect/persistence';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const consumedMessages = Metric.counter(METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, {
    description: 'Number of webhook deliveries received',
    incremental: true,
});
const processDuration = Metric.mapInput(
    Metric.histogram(METRIC_MESSAGING_PROCESS_DURATION, {
        description: 'Duration of webhook verification and decoding in seconds',
        boundaries: [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10],
    }),
    Duration.toSeconds,
);
const defaultDeduplicateTtl = Duration.hours(24);
const defaultMaxAttempts = 10;
const noDedup = {
    isSeen: Function.constant(Effect.succeed(false)),
    markSeen: Function.constant(Effect.void),
} as const;

// --- [SERVICES] ------------------------------------------------------------------------

class Receiver<S extends Schema.Top = Schema.Top, EResolve = never, RResolve = never, EDedup = never> {
    // --- [METRICS]

    static readonly metrics = {
        consumedMessages,
        processDuration,
    } as const;

    // --- [CONSTRUCTORS]

    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, Dedup extends { readonly storeId: string; readonly ttl?: Duration.Input | undefined } | undefined = undefined>(options: {
        readonly endpoint: Endpoint<
            Endpoint['protocol'] & {
                loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
                verifyMessage(
                    keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>,
                    input: {
                        readonly method: string;
                        readonly url: string;
                        readonly headers: Headers.Headers;
                        readonly body: Uint8Array;
                        readonly now: DateTime.Utc;
                        readonly tolerance: Duration.Duration;
                    },
                ): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError>;
            },
            Payload
        >;
        readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>;
        readonly resolveSecrets?: undefined;
        readonly requireContentType?: boolean | undefined;
        readonly deduplicate?: Dedup;
    }): Effect.Effect<Receiver<Payload, never, never, [Dedup] extends [undefined] ? never : Persistence.PersistenceError>, ELoad, RLoad | Digest.Digest | ([Dedup] extends [undefined] ? never : Persistence.BackingPersistence | Scope.Scope)>;
    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, ESec, RSec, Dedup extends { readonly storeId: string; readonly ttl?: Duration.Input | undefined } | undefined = undefined>(options: {
        readonly endpoint: Endpoint<
            Endpoint['protocol'] & {
                loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
                verifyMessage(
                    keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>,
                    input: {
                        readonly method: string;
                        readonly url: string;
                        readonly headers: Headers.Headers;
                        readonly body: Uint8Array;
                        readonly now: DateTime.Utc;
                        readonly tolerance: Duration.Duration;
                    },
                ): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError>;
            },
            Payload
        >;
        readonly secrets?: undefined;
        readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
        readonly requireContentType?: boolean | undefined;
        readonly deduplicate?: Dedup;
    }): Effect.Effect<Receiver<Payload, ESec | ELoad, RSec | RLoad, [Dedup] extends [undefined] ? never : Persistence.PersistenceError>, never, Digest.Digest | ([Dedup] extends [undefined] ? never : Persistence.BackingPersistence | Scope.Scope)>;
    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, ESec = never, RSec = never>(
        options: {
            readonly endpoint: Endpoint<
                Endpoint['protocol'] & {
                    loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
                    verifyMessage(
                        keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>,
                        input: {
                            readonly method: string;
                            readonly url: string;
                            readonly headers: Headers.Headers;
                            readonly body: Uint8Array;
                            readonly now: DateTime.Utc;
                            readonly tolerance: Duration.Duration;
                        },
                    ): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError>;
                },
                Payload
            >;
            readonly requireContentType?: boolean | undefined;
            readonly deduplicate?: { readonly storeId: string; readonly ttl?: Duration.Input | undefined } | undefined;
        } & ({ readonly secrets: Array.NonEmptyReadonlyArray<KeyInput>; readonly resolveSecrets?: undefined } | { readonly secrets?: undefined; readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<KeyInput>, ESec, RSec> }),
    ): Effect.Effect<Receiver<Payload, ESec | ELoad, RSec | RLoad, Persistence.PersistenceError>, ELoad, RLoad | Digest.Digest | Persistence.BackingPersistence | Scope.Scope> {
        return Effect.gen(function* () {
            const digest = yield* Digest.Digest;
            const load = (secret: KeyInput) => options.endpoint.protocol.loadKey(secret);
            const resolveKeys: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Key>, ESec | ELoad, RSec | RLoad> =
                options.secrets === undefined ? (headers) => Effect.flatMap(options.resolveSecrets(headers), Effect.forEach(load)) : Function.constant(Effect.succeed(yield* Effect.forEach(options.secrets, load)));
            const dedup = options.deduplicate === undefined ? noDedup : yield* makeDedup(options.deduplicate);
            return new Receiver(buildReceiver(options.endpoint, resolveKeys, digest, options.requireContentType ?? true, dedup));
        });
    }

    // --- [ROUTING]

    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, A, EH, RH, ESec = never, RSec = never, Dedup extends { readonly storeId: string; readonly ttl?: Duration.Input | undefined } | undefined = undefined>(
        endpoint: Endpoint<
            Endpoint['protocol'] & {
                loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
                verifyMessage(
                    keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>,
                    input: {
                        readonly method: string;
                        readonly url: string;
                        readonly headers: Headers.Headers;
                        readonly body: Uint8Array;
                        readonly now: DateTime.Utc;
                        readonly tolerance: Duration.Duration;
                    },
                ): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError>;
            },
            Payload
        >,
        options: {
            readonly path: HttpRouter.PathInput;
            readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>> | Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
            readonly resolveSecrets?: undefined;
            readonly handle: (delivery: { readonly id: string; readonly event: Payload['Type'] }) => Effect.Effect<A, EH, RH>;
            readonly requireContentType?: boolean | undefined;
            readonly deduplicate?: Dedup;
            readonly queue?: undefined;
            readonly uninterruptible?: boolean | undefined;
            readonly redactedParams?: readonly string[] | undefined;
        },
    ): Effect.Effect<
        HttpRouter.Route<EH | ([Dedup] extends [undefined] ? never : Persistence.PersistenceError) | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError, Exclude<RH | Payload['DecodingServices'], HttpRouter.Provided>>,
        ESec | ELoad,
        RSec | RLoad | Digest.Digest | ([Dedup] extends [undefined] ? never : Persistence.BackingPersistence | Scope.Scope)
    >;
    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, EH, RH, ESec = never, RSec = never, EDL = never, RDL = never, Dedup extends { readonly storeId: string; readonly ttl?: Duration.Input | undefined } | undefined = undefined>(
        endpoint: Endpoint<
            Endpoint['protocol'] & {
                loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
                verifyMessage(
                    keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>,
                    input: {
                        readonly method: string;
                        readonly url: string;
                        readonly headers: Headers.Headers;
                        readonly body: Uint8Array;
                        readonly now: DateTime.Utc;
                        readonly tolerance: Duration.Duration;
                    },
                ): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError>;
            },
            Payload
        >,
        options: {
            readonly path: HttpRouter.PathInput;
            readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>> | Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
            readonly resolveSecrets?: undefined;
            readonly handle: (delivery: { readonly id: string; readonly event: Payload['Type'] }, attempts: number) => Effect.Effect<unknown, EH, RH>;
            readonly requireContentType?: boolean | undefined;
            readonly deduplicate?: Dedup;
            readonly queue: Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & {
                readonly concurrency?: number | undefined;
                readonly onDeadLetter?: ((delivery: { readonly id: string; readonly event: Payload['Type'] }, cause: Cause.Cause<Types.NoInfer<EH>>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
            };
            readonly uninterruptible?: boolean | undefined;
            readonly redactedParams?: readonly string[] | undefined;
        },
    ): Effect.Effect<
        HttpRouter.Route<([Dedup] extends [undefined] ? never : Persistence.PersistenceError) | PersistedQueue.PersistedQueueError | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError, Exclude<Payload['EncodingServices'] | Payload['DecodingServices'], HttpRouter.Provided>>,
        ESec | ELoad | Cause.IllegalArgumentError,
        RSec | RLoad | Digest.Digest | ([Dedup] extends [undefined] ? never : Persistence.BackingPersistence) | PersistedQueue.PersistedQueueFactory | Scope.Scope | Payload['EncodingServices'] | Payload['DecodingServices'] | RH | RDL
    >;
    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, A, EH, RH, ESec, RSec, Dedup extends { readonly storeId: string; readonly ttl?: Duration.Input | undefined } | undefined = undefined>(
        endpoint: Endpoint<
            Endpoint['protocol'] & {
                loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
                verifyMessage(
                    keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>,
                    input: {
                        readonly method: string;
                        readonly url: string;
                        readonly headers: Headers.Headers;
                        readonly body: Uint8Array;
                        readonly now: DateTime.Utc;
                        readonly tolerance: Duration.Duration;
                    },
                ): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError>;
            },
            Payload
        >,
        options: {
            readonly path: HttpRouter.PathInput;
            readonly secrets?: undefined;
            readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
            readonly handle: (delivery: { readonly id: string; readonly event: Payload['Type'] }) => Effect.Effect<A, EH, RH>;
            readonly requireContentType?: boolean | undefined;
            readonly deduplicate?: Dedup;
            readonly queue?: undefined;
            readonly uninterruptible?: boolean | undefined;
            readonly redactedParams?: readonly string[] | undefined;
        },
    ): Effect.Effect<
        HttpRouter.Route<EH | ESec | ELoad | ([Dedup] extends [undefined] ? never : Persistence.PersistenceError) | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError, Exclude<RH | RSec | RLoad | Payload['DecodingServices'], HttpRouter.Provided>>,
        never,
        Digest.Digest | ([Dedup] extends [undefined] ? never : Persistence.BackingPersistence | Scope.Scope)
    >;
    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, EH, RH, ESec, RSec, EDL = never, RDL = never, Dedup extends { readonly storeId: string; readonly ttl?: Duration.Input | undefined } | undefined = undefined>(
        endpoint: Endpoint<
            Endpoint['protocol'] & {
                loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
                verifyMessage(
                    keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>,
                    input: {
                        readonly method: string;
                        readonly url: string;
                        readonly headers: Headers.Headers;
                        readonly body: Uint8Array;
                        readonly now: DateTime.Utc;
                        readonly tolerance: Duration.Duration;
                    },
                ): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError>;
            },
            Payload
        >,
        options: {
            readonly path: HttpRouter.PathInput;
            readonly secrets?: undefined;
            readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
            readonly handle: (delivery: { readonly id: string; readonly event: Payload['Type'] }, attempts: number) => Effect.Effect<unknown, EH, RH>;
            readonly requireContentType?: boolean | undefined;
            readonly deduplicate?: Dedup;
            readonly queue: Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & {
                readonly concurrency?: number | undefined;
                readonly onDeadLetter?: ((delivery: { readonly id: string; readonly event: Payload['Type'] }, cause: Cause.Cause<Types.NoInfer<EH>>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
            };
            readonly uninterruptible?: boolean | undefined;
            readonly redactedParams?: readonly string[] | undefined;
        },
    ): Effect.Effect<
        HttpRouter.Route<
            ESec | ELoad | ([Dedup] extends [undefined] ? never : Persistence.PersistenceError) | PersistedQueue.PersistedQueueError | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError,
            Exclude<RSec | RLoad | Payload['EncodingServices'] | Payload['DecodingServices'], HttpRouter.Provided>
        >,
        Cause.IllegalArgumentError,
        Digest.Digest | ([Dedup] extends [undefined] ? never : Persistence.BackingPersistence) | PersistedQueue.PersistedQueueFactory | Scope.Scope | Payload['EncodingServices'] | Payload['DecodingServices'] | RH | RDL
    >;
    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, EH, RH, ESec = never, RSec = never, EDL = never, RDL = never>(
        endpoint: Endpoint<
            Endpoint['protocol'] & {
                loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
                verifyMessage(
                    keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>,
                    input: {
                        readonly method: string;
                        readonly url: string;
                        readonly headers: Headers.Headers;
                        readonly body: Uint8Array;
                        readonly now: DateTime.Utc;
                        readonly tolerance: Duration.Duration;
                    },
                ): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError>;
            },
            Payload
        >,
        options: {
            readonly path: HttpRouter.PathInput;
            readonly handle: (delivery: { readonly id: string; readonly event: Payload['Type'] }, attempts: number) => Effect.Effect<unknown, EH, RH>;
            readonly requireContentType?: boolean | undefined;
            readonly deduplicate?: { readonly storeId: string; readonly ttl?: Duration.Input | undefined } | undefined;
            readonly queue?:
                | (Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & {
                      readonly concurrency?: number | undefined;
                      readonly onDeadLetter?: ((delivery: { readonly id: string; readonly event: Payload['Type'] }, cause: Cause.Cause<EH>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
                  })
                | undefined;
            readonly uninterruptible?: boolean | undefined;
            readonly redactedParams?: readonly string[] | undefined;
        } & (
            | { readonly secrets: Array.NonEmptyReadonlyArray<KeyInput> | Effect.Effect<Array.NonEmptyReadonlyArray<KeyInput>, ESec, RSec>; readonly resolveSecrets?: undefined }
            | { readonly secrets?: undefined; readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<KeyInput>, ESec, RSec> }
        ),
    ): Effect.Effect<
        HttpRouter.Route<EH | ESec | ELoad | Persistence.PersistenceError | PersistedQueue.PersistedQueueError | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError, Exclude<RH | RSec | RLoad | Payload['EncodingServices'] | Payload['DecodingServices'], HttpRouter.Provided>>,
        ESec | ELoad | Cause.IllegalArgumentError,
        RSec | RLoad | Digest.Digest | Persistence.BackingPersistence | PersistedQueue.PersistedQueueFactory | Scope.Scope | Payload['EncodingServices'] | Payload['DecodingServices'] | RH | RDL
    > {
        return Effect.gen(function* () {
            const receiver: Receiver<Payload, ESec | ELoad, RSec | RLoad, Persistence.PersistenceError> =
                options.secrets === undefined
                    ? yield* Receiver.make({
                          endpoint,
                          resolveSecrets: options.resolveSecrets,
                          requireContentType: options.requireContentType,
                          deduplicate: options.deduplicate,
                      })
                    : yield* Receiver.make({
                          endpoint,
                          secrets: Effect.isEffect(options.secrets) ? yield* options.secrets : options.secrets,
                          requireContentType: options.requireContentType,
                          deduplicate: options.deduplicate,
                      });
            const routeOptions = { uninterruptible: options.uninterruptible, redactedParams: options.redactedParams };
            if (options.queue === undefined) {
                return receiver.route(options.path, (delivery) => options.handle(delivery, 1), routeOptions);
            }
            const enqueue = yield* receiver.queue(options.queue, options.handle);
            return receiver.route(options.path, enqueue, routeOptions);
        });
    }

    static router<const Mounts extends readonly unknown[]>(
        mounts: Mounts & {
            readonly [I in keyof Mounts]: Mounts[I] extends Effect.Effect<HttpRouter.Route<infer ERoute, infer RRoute>, infer EBuild, infer RBuild> ? Effect.Effect<HttpRouter.Route<ERoute, RRoute>, EBuild, RBuild> : never;
        },
        options?: { readonly prefix?: string | undefined },
    ): Layer.Layer<
        never,
        Mounts[number] extends Effect.Effect<HttpRouter.Route<infer _ERoute, infer _RRoute>, infer EBuild, infer _RBuild> ? EBuild : never,
        | HttpRouter.HttpRouter
        | Exclude<Mounts[number] extends Effect.Effect<HttpRouter.Route<infer _ERoute, infer _RRoute>, infer _EBuild, infer RBuild> ? RBuild : never, Scope.Scope>
        | HttpRouter.Request.From<'Requires', Exclude<Mounts[number] extends Effect.Effect<HttpRouter.Route<infer _ERoute, infer RRoute>, infer _EBuild, infer _RBuild> ? RRoute : never, HttpRouter.Provided>>
        | HttpRouter.Request.From<'Error', Mounts[number] extends Effect.Effect<HttpRouter.Route<infer ERoute, infer _RRoute>, infer _EBuild, infer _RBuild> ? ERoute : never>
    >;
    static router<ERoute, RRoute, EBuild, RBuild>(
        mounts: readonly Effect.Effect<HttpRouter.Route<ERoute, RRoute>, EBuild, RBuild>[],
        options?: { readonly prefix?: string | undefined },
    ): Layer.Layer<never, EBuild, HttpRouter.HttpRouter | Exclude<RBuild, Scope.Scope> | HttpRouter.Request.From<'Requires', Exclude<RRoute, HttpRouter.Provided>> | HttpRouter.Request.From<'Error', ERoute>> {
        return HttpRouter.addAll(Effect.forEach(mounts, Function.identity), options);
    }

    // --- [INSTANCE]

    readonly endpoint: Endpoint<Endpoint['protocol'], S>;
    readonly verify: (
        headers: Headers.Headers,
        body: Uint8Array,
        request?: { readonly method?: string | undefined; readonly url?: string | undefined },
    ) => Effect.Effect<{ readonly id: string; readonly event: S['Type'] }, EResolve | CryptoError.CryptoError | Schema.SchemaError | WebhookError, RResolve | S['DecodingServices']>;
    readonly receive: <A, E, R>(
        accept: (delivery: { readonly id: string; readonly event: S['Type'] }) => Effect.Effect<A, E, R>,
    ) => Effect.Effect<HttpServerResponse.HttpServerResponse, E | EDedup | EResolve | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError, R | RResolve | S['DecodingServices'] | HttpServerRequest.HttpServerRequest>;
    readonly queue: <E, R, EDL = never, RDL = never>(
        options: Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & {
            readonly concurrency?: number | undefined;
            readonly onDeadLetter?: ((delivery: { readonly id: string; readonly event: S['Type'] }, cause: Cause.Cause<Types.NoInfer<E>>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
        },
        handle: (delivery: { readonly id: string; readonly event: S['Type'] }, attempts: number) => Effect.Effect<unknown, E, R>,
    ) => Effect.Effect<
        (delivery: { readonly id: string; readonly event: S['Type'] }, offer?: Omit<NonNullable<Parameters<PersistedQueue.PersistedQueue<never>['offer']>[1]>, 'id'>) => Effect.Effect<string, PersistedQueue.PersistedQueueError | Schema.SchemaError, S['EncodingServices'] | S['DecodingServices']>,
        Cause.IllegalArgumentError,
        PersistedQueue.PersistedQueueFactory | Scope.Scope | S['EncodingServices'] | S['DecodingServices'] | R | RDL
    >;
    readonly route: <A, E, R>(
        path: HttpRouter.PathInput,
        accept: (delivery: { readonly id: string; readonly event: S['Type'] }) => Effect.Effect<A, E, R>,
        options?: { readonly uninterruptible?: boolean | undefined; readonly redactedParams?: readonly string[] | undefined },
    ) => HttpRouter.Route<E | EDedup | EResolve | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError, Exclude<R | RResolve | S['DecodingServices'], HttpRouter.Provided>>;
    readonly toWebHandler: <A, E, R>(
        accept: (delivery: { readonly id: string; readonly event: S['Type'] }) => Effect.Effect<A, E, R>,
        options?: { readonly middleware?: HttpMiddleware.HttpMiddleware | undefined },
    ) => Effect.Effect<(request: Request, context?: Context.Context<never>) => Promise<Response>, never, Exclude<R | RResolve | S['DecodingServices'], HttpServerRequest.HttpServerRequest | Scope.Scope>>;

    private constructor(parts: {
        readonly endpoint: Receiver<S, EResolve, RResolve, EDedup>['endpoint'];
        readonly verify: Receiver<S, EResolve, RResolve, EDedup>['verify'];
        readonly receive: Receiver<S, EResolve, RResolve, EDedup>['receive'];
        readonly queue: Receiver<S, EResolve, RResolve, EDedup>['queue'];
        readonly route: Receiver<S, EResolve, RResolve, EDedup>['route'];
        readonly toWebHandler: Receiver<S, EResolve, RResolve, EDedup>['toWebHandler'];
    }) {
        this.endpoint = parts.endpoint;
        this.verify = parts.verify;
        this.receive = parts.receive;
        this.queue = parts.queue;
        this.route = parts.route;
        this.toWebHandler = parts.toWebHandler;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const failureAttributes = (exit: Exit.Exit<unknown, unknown>): Readonly<Record<string, string>> => {
    if (Exit.isSuccess(exit)) {
        return {};
    }
    if (Cause.hasInterruptsOnly(exit.cause)) {
        return { [ATTR_ERROR_TYPE]: 'cancelled' };
    }
    const failure = Cause.squash(exit.cause);
    return {
        [ATTR_ERROR_TYPE]: Predicate.isObject(failure) && Predicate.hasProperty(failure, '_tag') && Predicate.isString(failure._tag) ? failure._tag : ERROR_TYPE_VALUE_OTHER,
    };
};

const measureVerify = <A, E, R>(effect: Effect.Effect<A, E, R>): Effect.Effect<A, E, R> =>
    Effect.gen(function* () {
        const [elapsed, exit] = yield* effect.pipe(Effect.exit, Effect.timed);
        const attributes = {
            [ATTR_MESSAGING_SYSTEM_NAME]: 'webhook',
            [ATTR_MESSAGING_OPERATION_NAME]: 'receive',
            ...failureAttributes(exit),
        };
        yield* Metric.update(Metric.withAttributes(consumedMessages, attributes), 1);
        yield* Metric.update(Metric.withAttributes(processDuration, attributes), elapsed);
        return yield* exit;
    }).pipe(Effect.withSpan('Webhook.verify'));

const makeDedup = Effect.fnUntraced(function* (options: { readonly storeId: string; readonly ttl?: Duration.Input | undefined }) {
    const ttl = options.ttl === undefined ? defaultDeduplicateTtl : Duration.fromInputUnsafe(options.ttl);
    if (Duration.isLessThan(ttl, Duration.zero)) {
        return yield* Effect.die(new Cause.IllegalArgumentError(`deduplicate.ttl must be non-negative, received ${Duration.format(ttl)}`));
    }
    const backing = yield* Persistence.BackingPersistence;
    const store = yield* backing.make(options.storeId);
    return {
        isSeen: (id: string) => Effect.map(store.get(id), (existing) => existing !== undefined),
        markSeen: (id: string) => store.set(id, { seen: true }, ttl),
    };
});

const runQueuedDelivery = <A, E, R, EDL, RDL>(
    delivery: { readonly id: string; readonly event: A },
    attempts: number,
    maxAttempts: number,
    handle: (delivery: { readonly id: string; readonly event: A }, attempts: number) => Effect.Effect<unknown, E, R>,
    onDeadLetter: ((delivery: { readonly id: string; readonly event: A }, cause: Cause.Cause<E>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined,
): Effect.Effect<unknown, E, R | RDL> => {
    const attempt = handle(delivery, attempts);
    if (onDeadLetter === undefined || attempts < maxAttempts) {
        return attempt;
    }
    return Effect.tapCause(attempt, (cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : Effect.ignore(onDeadLetter(delivery, cause, attempts))));
};

const requestUrl = (incoming: HttpServerRequest.HttpServerRequest): string =>
    Option.match(HttpServerRequest.toURL(incoming.url === incoming.originalUrl ? incoming : incoming.modify({ url: incoming.originalUrl })), {
        onSome: (parsed) => parsed.href,
        onNone: () => incoming.originalUrl,
    });

const buildReceiver = <Key, Payload extends Schema.Top, EResolve, RResolve, EDedup>(
    endpoint: Endpoint<
        Endpoint['protocol'] & {
            verifyMessage(
                keys: Array.NonEmptyReadonlyArray<Key>,
                input: {
                    readonly method: string;
                    readonly url: string;
                    readonly headers: Headers.Headers;
                    readonly body: Uint8Array;
                    readonly now: DateTime.Utc;
                    readonly tolerance: Duration.Duration;
                },
            ): Effect.Effect<{ readonly id: Option.Option<string> }, CryptoError.CryptoError | WebhookError>;
        },
        Payload
    >,
    resolveKeys: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Key>, EResolve, RResolve>,
    digest: Digest.Digest['Service'],
    requireContentType: boolean,
    dedup: { readonly isSeen: (id: string) => Effect.Effect<boolean, EDedup>; readonly markSeen: (id: string) => Effect.Effect<void, EDedup> },
) => {
    const verify: Receiver<Payload, EResolve, RResolve, EDedup>['verify'] = (headers, body, request) =>
        measureVerify(
            Effect.gen(function* () {
                const [keys, now] = yield* Effect.all([resolveKeys(headers), DateTime.now]);
                const verified = yield* endpoint.protocol.verifyMessage(keys, {
                    method: request?.method ?? 'POST',
                    url: request?.url ?? 'https://webhook.local/',
                    headers,
                    body,
                    now,
                    tolerance: endpoint.tolerance,
                });
                const event = yield* endpoint.decode(body);
                const id = yield* Option.match(verified.id, {
                    onSome: Effect.succeed,
                    onNone: () => digest.digestHex(Digest.sha256, body),
                });
                return { id, event };
            }),
        );

    const receive: Receiver<Payload, EResolve, RResolve, EDedup>['receive'] = Effect.fnUntraced(function* <A, E, R>(accept: (delivery: { readonly id: string; readonly event: Payload['Type'] }) => Effect.Effect<A, E, R>) {
        const incoming = yield* HttpServerRequest.HttpServerRequest;
        const header = Headers.get(incoming.headers, 'content-type');
        if (requireContentType && !Option.exists(header, (value) => endpoint.matchesContentType(value))) {
            return yield* WebhookError.of({ _tag: 'UnsupportedMediaType', received: header, expected: endpoint.contentType }, 'content-type')();
        }
        const buffer = yield* Effect.provideService(incoming.arrayBuffer, HttpServerRequest.MaxBodySize, endpoint.maxBodySize);
        const delivery = yield* verify(incoming.headers, new Uint8Array(buffer), { method: incoming.method, url: requestUrl(incoming) });
        if (yield* dedup.isSeen(delivery.id)) {
            return HttpServerResponse.empty();
        }
        const result = yield* accept(delivery);
        yield* dedup.markSeen(delivery.id);
        return HttpServerResponse.isHttpServerResponse(result) ? result : HttpServerResponse.empty();
    });

    const queue: Receiver<Payload, EResolve, RResolve, EDedup>['queue'] = Effect.fnUntraced(function* <E, R, EDL = never, RDL = never>(
        options: Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & {
            readonly concurrency?: number | undefined;
            readonly onDeadLetter?: ((delivery: { readonly id: string; readonly event: Payload['Type'] }, cause: Cause.Cause<Types.NoInfer<E>>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
        },
        handle: (delivery: { readonly id: string; readonly event: Payload['Type'] }, attempts: number) => Effect.Effect<unknown, E, R>,
    ) {
        const { concurrency = 1, onDeadLetter, ...queueOptions } = options;
        if (!Number.isInteger(concurrency) || concurrency < 1) {
            return yield* new Cause.IllegalArgumentError(`concurrency must be an integer >= 1, received ${concurrency}`);
        }
        const persisted = yield* PersistedQueue.make({ ...queueOptions, schema: endpoint.payload });
        const maxAttempts = queueOptions.maxAttempts ?? defaultMaxAttempts;
        const worker = persisted.take((event, { id, attempts }) => runQueuedDelivery({ id, event }, attempts, maxAttempts, handle, onDeadLetter)).pipe(Effect.ignoreCause({ log: 'Warn', message: `${queueOptions.name}: webhook queue work failed` }), Effect.forever);
        yield* Effect.forEach(Array.range(1, concurrency), () => Effect.forkScoped(worker), { discard: true });
        return ({ id, event }, offer) => persisted.offer(event, { ...offer, id });
    });

    const route: Receiver<Payload, EResolve, RResolve, EDedup>['route'] = (path, accept, options) => HttpRouter.route('POST', path, receive(accept), options);

    const toWebHandler: Receiver<Payload, EResolve, RResolve, EDedup>['toWebHandler'] = <A, E, R>(accept: (delivery: { readonly id: string; readonly event: Payload['Type'] }) => Effect.Effect<A, E, R>, options?: { readonly middleware?: HttpMiddleware.HttpMiddleware | undefined }) => {
        const effect = receive(accept);
        return Effect.map(Effect.context<Exclude<R | RResolve | Payload['DecodingServices'], HttpServerRequest.HttpServerRequest | Scope.Scope>>(), (context) =>
            HttpEffect.toWebHandlerWith<Exclude<R | RResolve | Payload['DecodingServices'], HttpServerRequest.HttpServerRequest | Scope.Scope>, Effect.Services<typeof effect>, never>(context)(effect, options?.middleware),
        );
    };

    return { endpoint, verify, receive, queue, route, toWebHandler };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Receiver };
