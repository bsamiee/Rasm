import { METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { type Array, Cause, type Context, DateTime, Duration, Effect, Function, type Layer, Option, type Schema, type Scope, type Types } from 'effect';
import { type CryptoError, Digest } from 'effect/crypto';
import { Headers, HttpEffect, type HttpMiddleware, HttpRouter, type HttpServerError, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { type PersistedQueue, Persistence } from 'effect/persistence';
import { Delivery } from '#/delivery';
import type { Endpoint } from '#/endpoint';
import { WebhookError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type VerifyInput = Parameters<Endpoint['protocol']['verifyMessage']>[1];
type VerifyingProtocol<KeyInput, Key, ELoad, RLoad> = Endpoint['protocol'] & {
    loadKey(input: KeyInput): Effect.Effect<Key, ELoad, RLoad>;
    verifyMessage(keys: Array.NonEmptyReadonlyArray<Types.NoInfer<Key>>, input: VerifyInput): ReturnType<Endpoint['protocol']['verifyMessage']>;
};
interface DeduplicationOptions {
    readonly storeId: string;
    readonly ttl?: Duration.Input | undefined;
}
type QueueOptions<A, E, EDL, RDL> = Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & {
    readonly concurrency?: number | undefined;
    readonly onDeadLetter?: ((delivery: { readonly id: string; readonly event: A }, cause: Cause.Cause<Types.NoInfer<E>>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const telemetry = Delivery.telemetry({
    span: 'Webhook.verify',
    operation: 'receive',
    count: { name: METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, description: 'Number of webhook deliveries received' },
    duration: { name: METRIC_MESSAGING_PROCESS_DURATION, description: 'Duration of webhook verification and decoding in seconds' },
});
const defaultDeduplicateTtl = Duration.hours(24);
const noDeduplication = {
    isSeen: Function.constant(Effect.succeed(false)),
    markSeen: Function.constant(Effect.void),
} as const;

// --- [SERVICES] ------------------------------------------------------------------------

class Receiver<S extends Schema.Top = Schema.Top, EResolve = never, RResolve = never, EDeduplication = never> {
    // --- [METRICS]

    static readonly metrics = {
        consumedMessages: telemetry.messages,
        processDuration: telemetry.duration,
    } as const;

    // --- [CONSTRUCTORS]

    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, Deduplication extends DeduplicationOptions | undefined = undefined>(options: {
        readonly endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>;
        readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>;
        readonly resolveSecrets?: undefined;
        readonly requireContentType?: boolean | undefined;
        readonly deduplicate?: Deduplication;
    }): Effect.Effect<Receiver<Payload, never, never, [Deduplication] extends [undefined] ? never : Persistence.PersistenceError>, ELoad, RLoad | Digest.Digest | ([Deduplication] extends [undefined] ? never : Persistence.BackingPersistence | Scope.Scope)>;
    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, ESec, RSec, Deduplication extends DeduplicationOptions | undefined = undefined>(options: {
        readonly endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>;
        readonly secrets?: undefined;
        readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
        readonly requireContentType?: boolean | undefined;
        readonly deduplicate?: Deduplication;
    }): Effect.Effect<Receiver<Payload, ESec | ELoad, RSec | RLoad, [Deduplication] extends [undefined] ? never : Persistence.PersistenceError>, never, Digest.Digest | ([Deduplication] extends [undefined] ? never : Persistence.BackingPersistence | Scope.Scope)>;
    static make<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, ESec = never, RSec = never>(
        options: {
            readonly endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>;
            readonly requireContentType?: boolean | undefined;
            readonly deduplicate?: DeduplicationOptions | undefined;
        } & ({ readonly secrets: Array.NonEmptyReadonlyArray<KeyInput>; readonly resolveSecrets?: undefined } | { readonly secrets?: undefined; readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<KeyInput>, ESec, RSec> }),
    ): Effect.Effect<Receiver<Payload, ESec | ELoad, RSec | RLoad, Persistence.PersistenceError>, ELoad, RLoad | Digest.Digest | Persistence.BackingPersistence | Scope.Scope> {
        return Effect.gen(function* () {
            const digest = yield* Digest.Digest;
            const load = (secret: KeyInput) => options.endpoint.protocol.loadKey(secret);
            const resolveKeys: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Key>, ESec | ELoad, RSec | RLoad> =
                options.secrets === undefined ? (headers) => Effect.flatMap(options.resolveSecrets(headers), Effect.forEach(load)) : Function.constant(Effect.succeed(yield* Effect.forEach(options.secrets, load)));
            const verifySignature = (headers: Headers.Headers, input: Omit<VerifyInput, 'now'>) => Effect.flatMap(Effect.all([resolveKeys(headers), DateTime.now]), ([keys, now]) => options.endpoint.protocol.verifyMessage(keys, { ...input, now }));
            const { deduplicate } = options;
            if (deduplicate === undefined) {
                return new Receiver(options.endpoint, verifySignature, digest, options.requireContentType ?? true, noDeduplication);
            }
            const ttl = deduplicate.ttl === undefined ? defaultDeduplicateTtl : Duration.fromInputUnsafe(deduplicate.ttl);
            if (Duration.isLessThan(ttl, Duration.zero)) {
                return yield* Effect.die(new Cause.IllegalArgumentError(`deduplicate.ttl must be non-negative, received ${Duration.format(ttl)}`));
            }
            const backing = yield* Persistence.BackingPersistence;
            const store = yield* backing.make(deduplicate.storeId);
            return new Receiver(options.endpoint, verifySignature, digest, options.requireContentType ?? true, {
                isSeen: (id: string) => Effect.map(store.get(id), (existing) => existing !== undefined),
                markSeen: (id: string) => store.set(id, { seen: true }, ttl),
            });
        });
    }

    // --- [ROUTING]

    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, A, EH, RH, ESec = never, RSec = never, Deduplication extends DeduplicationOptions | undefined = undefined>(
        endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>,
        options: {
            readonly path: HttpRouter.PathInput;
            readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>> | Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
            readonly resolveSecrets?: undefined;
            readonly handle: (delivery: { readonly id: string; readonly event: Payload['Type'] }) => Effect.Effect<A, EH, RH>;
            readonly requireContentType?: boolean | undefined;
            readonly deduplicate?: Deduplication;
            readonly queue?: undefined;
            readonly uninterruptible?: boolean | undefined;
            readonly redactedParams?: readonly string[] | undefined;
        },
    ): Effect.Effect<
        HttpRouter.Route<EH | ([Deduplication] extends [undefined] ? never : Persistence.PersistenceError) | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError, Exclude<RH | Payload['DecodingServices'], HttpRouter.Provided>>,
        ESec | ELoad,
        RSec | RLoad | Digest.Digest | ([Deduplication] extends [undefined] ? never : Persistence.BackingPersistence | Scope.Scope)
    >;
    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, EH, RH, ESec = never, RSec = never, EDL = never, RDL = never, Deduplication extends DeduplicationOptions | undefined = undefined>(
        endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>,
        options: {
            readonly path: HttpRouter.PathInput;
            readonly secrets: Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>> | Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
            readonly resolveSecrets?: undefined;
            readonly handle: (delivery: { readonly id: string; readonly event: Payload['Type'] }, attempts: number) => Effect.Effect<unknown, EH, RH>;
            readonly requireContentType?: boolean | undefined;
            readonly deduplicate?: Deduplication;
            readonly queue: QueueOptions<Payload['Type'], EH, EDL, RDL>;
            readonly uninterruptible?: boolean | undefined;
            readonly redactedParams?: readonly string[] | undefined;
        },
    ): Effect.Effect<
        HttpRouter.Route<
            ([Deduplication] extends [undefined] ? never : Persistence.PersistenceError) | PersistedQueue.PersistedQueueError | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError,
            Exclude<Payload['EncodingServices'] | Payload['DecodingServices'], HttpRouter.Provided>
        >,
        ESec | ELoad | Cause.IllegalArgumentError,
        RSec | RLoad | Digest.Digest | ([Deduplication] extends [undefined] ? never : Persistence.BackingPersistence) | PersistedQueue.PersistedQueueFactory | Scope.Scope | Payload['EncodingServices'] | Payload['DecodingServices'] | RH | RDL
    >;
    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, A, EH, RH, ESec, RSec, Deduplication extends DeduplicationOptions | undefined = undefined>(
        endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>,
        options: {
            readonly path: HttpRouter.PathInput;
            readonly secrets?: undefined;
            readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
            readonly handle: (delivery: { readonly id: string; readonly event: Payload['Type'] }) => Effect.Effect<A, EH, RH>;
            readonly requireContentType?: boolean | undefined;
            readonly deduplicate?: Deduplication;
            readonly queue?: undefined;
            readonly uninterruptible?: boolean | undefined;
            readonly redactedParams?: readonly string[] | undefined;
        },
    ): Effect.Effect<
        HttpRouter.Route<EH | ESec | ELoad | ([Deduplication] extends [undefined] ? never : Persistence.PersistenceError) | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError, Exclude<RH | RSec | RLoad | Payload['DecodingServices'], HttpRouter.Provided>>,
        never,
        Digest.Digest | ([Deduplication] extends [undefined] ? never : Persistence.BackingPersistence | Scope.Scope)
    >;
    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, EH, RH, ESec, RSec, EDL = never, RDL = never, Deduplication extends DeduplicationOptions | undefined = undefined>(
        endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>,
        options: {
            readonly path: HttpRouter.PathInput;
            readonly secrets?: undefined;
            readonly resolveSecrets: (headers: Headers.Headers) => Effect.Effect<Array.NonEmptyReadonlyArray<Types.NoInfer<KeyInput>>, ESec, RSec>;
            readonly handle: (delivery: { readonly id: string; readonly event: Payload['Type'] }, attempts: number) => Effect.Effect<unknown, EH, RH>;
            readonly requireContentType?: boolean | undefined;
            readonly deduplicate?: Deduplication;
            readonly queue: QueueOptions<Payload['Type'], EH, EDL, RDL>;
            readonly uninterruptible?: boolean | undefined;
            readonly redactedParams?: readonly string[] | undefined;
        },
    ): Effect.Effect<
        HttpRouter.Route<
            ESec | ELoad | ([Deduplication] extends [undefined] ? never : Persistence.PersistenceError) | PersistedQueue.PersistedQueueError | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError,
            Exclude<RSec | RLoad | Payload['EncodingServices'] | Payload['DecodingServices'], HttpRouter.Provided>
        >,
        Cause.IllegalArgumentError,
        Digest.Digest | ([Deduplication] extends [undefined] ? never : Persistence.BackingPersistence) | PersistedQueue.PersistedQueueFactory | Scope.Scope | Payload['EncodingServices'] | Payload['DecodingServices'] | RH | RDL
    >;
    static mount<KeyInput, Key, ELoad, RLoad, Payload extends Schema.Top, EH, RH, ESec = never, RSec = never, EDL = never, RDL = never>(
        endpoint: Endpoint<VerifyingProtocol<KeyInput, Key, ELoad, RLoad>, Payload>,
        options: {
            readonly path: HttpRouter.PathInput;
            readonly handle: (delivery: { readonly id: string; readonly event: Payload['Type'] }, attempts: number) => Effect.Effect<unknown, EH, RH>;
            readonly requireContentType?: boolean | undefined;
            readonly deduplicate?: DeduplicationOptions | undefined;
            readonly queue?: QueueOptions<Payload['Type'], EH, EDL, RDL> | undefined;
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
    readonly #verifySignature: (headers: Headers.Headers, input: Omit<VerifyInput, 'now'>) => Effect.Effect<{ readonly id: Option.Option<string> }, EResolve | CryptoError.CryptoError | WebhookError, RResolve>;
    readonly #digest: Digest.Digest['Service'];
    readonly #requireContentType: boolean;
    readonly #deduplication: { readonly isSeen: (id: string) => Effect.Effect<boolean, EDeduplication>; readonly markSeen: (id: string) => Effect.Effect<void, EDeduplication> };

    private constructor(
        endpoint: Endpoint<Endpoint['protocol'], S>,
        verifySignature: (headers: Headers.Headers, input: Omit<VerifyInput, 'now'>) => Effect.Effect<{ readonly id: Option.Option<string> }, EResolve | CryptoError.CryptoError | WebhookError, RResolve>,
        digest: Digest.Digest['Service'],
        requireContentType: boolean,
        deduplication: { readonly isSeen: (id: string) => Effect.Effect<boolean, EDeduplication>; readonly markSeen: (id: string) => Effect.Effect<void, EDeduplication> },
    ) {
        this.endpoint = endpoint;
        this.#verifySignature = verifySignature;
        this.#digest = digest;
        this.#requireContentType = requireContentType;
        this.#deduplication = deduplication;
    }

    verify(headers: Headers.Headers, body: Uint8Array, request?: { readonly method?: string | undefined; readonly url?: string | undefined }): Effect.Effect<{ readonly id: string; readonly event: S['Type'] }, EResolve | CryptoError.CryptoError | Schema.SchemaError | WebhookError, RResolve | S['DecodingServices']> {
        return telemetry.measure(
            Effect.gen({ self: this }, function* () {
                const verified = yield* this.#verifySignature(headers, {
                    method: request?.method ?? 'POST',
                    url: request?.url ?? 'https://webhook.local/',
                    headers,
                    body,
                    tolerance: this.endpoint.tolerance,
                });
                const event = yield* this.endpoint.decode(body);
                const id = yield* Option.match(verified.id, {
                    onSome: Effect.succeed,
                    onNone: () => this.#digest.digestHex(Digest.sha256, body),
                });
                return { id, event };
            }),
        );
    }

    receive<A, E, R>(
        accept: (delivery: { readonly id: string; readonly event: S['Type'] }) => Effect.Effect<A, E, R>,
    ): Effect.Effect<HttpServerResponse.HttpServerResponse, E | EDeduplication | EResolve | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError, R | RResolve | S['DecodingServices'] | HttpServerRequest.HttpServerRequest> {
        return Effect.gen({ self: this }, function* () {
            const incoming = yield* HttpServerRequest.HttpServerRequest;
            const header = Headers.get(incoming.headers, 'content-type');
            if (this.#requireContentType && !Option.exists(header, (value) => this.endpoint.matchesContentType(value))) {
                return yield* WebhookError.of({ _tag: 'UnsupportedMediaType', received: header, expected: this.endpoint.contentType }, 'content-type')();
            }
            const buffer = yield* Effect.provideService(incoming.arrayBuffer, HttpServerRequest.MaxBodySize, this.endpoint.maxBodySize);
            const url = Option.match(HttpServerRequest.toURL(incoming.url === incoming.originalUrl ? incoming : incoming.modify({ url: incoming.originalUrl })), {
                onSome: (parsed) => parsed.href,
                onNone: () => incoming.originalUrl,
            });
            const delivery = yield* this.verify(incoming.headers, new Uint8Array(buffer), { method: incoming.method, url });
            if (yield* this.#deduplication.isSeen(delivery.id)) {
                return HttpServerResponse.empty();
            }
            const result = yield* accept(delivery);
            yield* this.#deduplication.markSeen(delivery.id);
            return HttpServerResponse.isHttpServerResponse(result) ? result : HttpServerResponse.empty();
        });
    }

    queue<E, R, EDL = never, RDL = never>(
        options: QueueOptions<S['Type'], E, EDL, RDL>,
        handle: (delivery: { readonly id: string; readonly event: S['Type'] }, attempts: number) => Effect.Effect<unknown, E, R>,
    ): Effect.Effect<
        (delivery: { readonly id: string; readonly event: S['Type'] }, offer?: Omit<NonNullable<Parameters<PersistedQueue.PersistedQueue<never>['offer']>[1]>, 'id'>) => Effect.Effect<string, PersistedQueue.PersistedQueueError | Schema.SchemaError, S['EncodingServices'] | S['DecodingServices']>,
        Cause.IllegalArgumentError,
        PersistedQueue.PersistedQueueFactory | Scope.Scope | S['EncodingServices'] | S['DecodingServices'] | R | RDL
    > {
        return Effect.map(
            Delivery.workers(this.endpoint.payload, (event, id) => ({ id, event }), handle, { ...options, failureMessage: 'webhook queue work failed' }),
            (persisted) =>
                ({ id, event }, offer) =>
                    persisted.offer(event, { ...offer, id }),
        );
    }

    route<A, E, R>(
        path: HttpRouter.PathInput,
        accept: (delivery: { readonly id: string; readonly event: S['Type'] }) => Effect.Effect<A, E, R>,
        options?: { readonly uninterruptible?: boolean | undefined; readonly redactedParams?: readonly string[] | undefined },
    ): HttpRouter.Route<E | EDeduplication | EResolve | CryptoError.CryptoError | HttpServerError.HttpServerError | Schema.SchemaError | WebhookError, Exclude<R | RResolve | S['DecodingServices'], HttpRouter.Provided>> {
        return HttpRouter.route('POST', path, this.receive(accept), options);
    }

    toWebHandler<A, E, R>(
        accept: (delivery: { readonly id: string; readonly event: S['Type'] }) => Effect.Effect<A, E, R>,
        options?: { readonly middleware?: HttpMiddleware.HttpMiddleware | undefined },
    ): Effect.Effect<(request: Request, context?: Context.Context<never>) => Promise<Response>, never, Exclude<R | RResolve | S['DecodingServices'], HttpServerRequest.HttpServerRequest | Scope.Scope>> {
        const effect = this.receive(accept);
        return Effect.map(Effect.context<Exclude<R | RResolve | S['DecodingServices'], HttpServerRequest.HttpServerRequest | Scope.Scope>>(), (context) =>
            HttpEffect.toWebHandlerWith<Exclude<R | RResolve | S['DecodingServices'], HttpServerRequest.HttpServerRequest | Scope.Scope>, Effect.Services<typeof effect>, never>(context)(effect, options?.middleware),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Receiver };
