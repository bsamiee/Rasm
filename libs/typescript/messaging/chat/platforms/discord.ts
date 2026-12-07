import { DiscordChat } from '@effect/chat-discord';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Receiver } from '@rasm/webhooks/receiver';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { DispatchHook, type DispatchHookContext } from 'dfx/DiscordGateway/Shard/DispatchHook';
import { type ShardState, ShardStateStore } from 'dfx/DiscordGateway/Shard/StateStore';
import { DiscordREST } from 'dfx/DiscordREST';
import { GatewayCloseCodes, type GatewayDispatchPayload, InteractionCallbackTypes, InteractionTypes, make as makeDiscordRest } from 'dfx/types';
import { ByteSize, Cause, Context, DateTime, Duration, Effect, Function, Layer, Option, Predicate, type Redacted, Ref, Schedule, Schema } from 'effect';
import { Chat, type ChatHandler, type ChatInteraction } from 'effect/chat';
import type { Signature } from 'effect/crypto';
import { HttpClient, HttpClientRequest, HttpClientResponse, HttpRouter, HttpServerResponse } from 'effect/http';
import { Persistence } from 'effect/persistence';
import { ChatRuntimeError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface WatchdogSnapshot {
    readonly shard: readonly [id: number, count: number];
    readonly sessionId: string;
    readonly sequence: number | null;
    readonly lastDispatchAt: DateTime.Utc;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULTS = { deadline: Duration.seconds(2), tolerance: Duration.minutes(5), maxBodySize: ByteSize.mebibytes(1), quietThreshold: Duration.seconds(90), checkInterval: Duration.seconds(15), dispatchBudget: Duration.seconds(30) } as const;
const FATAL_CLOSE_CODES: ReadonlySet<number> = new Set([GatewayCloseCodes.AuthenticationFailed, GatewayCloseCodes.InvalidShard, GatewayCloseCodes.ShardingRequired, GatewayCloseCodes.InvalidAPIVersion, GatewayCloseCodes.InvalidIntents, GatewayCloseCodes.DisallowedIntents]);
const DEFERRED_UPDATE = HttpServerResponse.jsonUnsafe({ type: InteractionCallbackTypes.DEFERRED_UPDATE_MESSAGE });

// --- [MODELS] --------------------------------------------------------------------------

const PersistedShardState = Schema.Struct({ resumeUrl: Schema.String, sequence: Schema.NullOr(Schema.Finite), sessionId: Schema.String });

const interactionEndpoint = Endpoint.make({
    protocol: Scheme.discord,
    payload: Schema.StructWithRest(Schema.Struct({ type: Schema.Finite }), [Schema.JsonObject]),
    handshake: (payload) => (payload.type === InteractionTypes.PING ? HttpServerResponse.jsonUnsafe({ type: InteractionCallbackTypes.PONG }) : undefined),
});

// --- [SERVICES] ------------------------------------------------------------------------

const CaptureSlot = Context.Reference<Option.Option<Ref.Ref<Option.Option<Uint8Array>>>>('@rasm/chat/platforms/discord/CaptureSlot', { defaultValue: Option.none });

const captureHttp = HttpClient.make((request) =>
    Effect.gen(function* () {
        const slot = yield* CaptureSlot;
        if (Option.isSome(slot) && request.body._tag === 'Uint8Array') {
            yield* Ref.set(slot.value, Option.some(request.body.body));
        }
        return HttpClientResponse.fromWeb(request, new Response(null, { status: 204 }));
    }),
).pipe(HttpClient.mapRequest(HttpClientRequest.prependUrl('https://discord.com/api/v10')));

const buildInteractionAdapter = DiscordChat.layer.pipe(
    Layer.provide(Chat.layer),
    Layer.provide(Layer.succeed(HttpClient.HttpClient, captureHttp)),
    Layer.provide(Layer.succeed(DiscordREST, DiscordREST.of({ ...makeDiscordRest(captureHttp), withFormData: () => Function.identity, withFiles: () => Function.identity }))),
    Layer.build,
    Effect.scoped,
    Effect.map(Context.get(DiscordChat.DiscordChat)),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseDuration = (name: string, input: Duration.Input | undefined, fallback: Duration.Duration) =>
    Duration.fromInput(input ?? fallback).pipe(
        Option.filter(Predicate.not(Duration.isNegative)),
        Effect.fromOption(() => new Cause.IllegalArgumentError(`${name} must be a non-negative duration`)),
    );

const dispatchInteraction = (discord: DiscordChat.DiscordChat['Service'], deadline: Duration.Duration) =>
    Effect.fnUntraced(function* ({ event }: { readonly event: unknown }) {
        const normalized = DiscordChat.normalizeInteraction(event);
        if (Option.isNone(normalized)) {
            return DEFERRED_UPDATE;
        }
        const captured = yield* Ref.make(Option.none<Uint8Array>());
        yield* discord.interaction(event, { deadline }).pipe(Effect.provideService(CaptureSlot, Option.some(captured)));
        return Option.match(yield* Ref.get(captured), {
            onSome: (body) => HttpServerResponse.uint8Array(body, { contentType: 'application/json' }),
            onNone: () => (normalized.value._tag === 'ButtonClicked' || normalized.value._tag === 'SelectChanged' ? DEFERRED_UPDATE : HttpServerResponse.empty({ status: 503 })),
        });
    });

const interactionsHandler = (options: { readonly publicKey: Redacted.Redacted<string> | Signature.PublicKey<Signature.Ed25519>; readonly deadline?: Duration.Input | undefined; readonly tolerance?: Duration.Input | undefined; readonly maxBodySize?: ByteSize.Input | undefined }) =>
    Effect.all([
        parseDuration('deadline', options.deadline, DEFAULTS.deadline),
        parseDuration('tolerance', options.tolerance, DEFAULTS.tolerance),
        options.maxBodySize === undefined ? Effect.succeed(DEFAULTS.maxBodySize) : ByteSize.fromInput(options.maxBodySize).pipe(Effect.fromOption(() => new Cause.IllegalArgumentError('maxBodySize must be a valid byte size'))),
        buildInteractionAdapter,
    ]).pipe(
        Effect.flatMap(([deadline, tolerance, maxBodySize, discord]) =>
            Receiver.make({ endpoint: interactionEndpoint.with({ tolerance, maxBodySize }), secrets: [options.publicKey] }).pipe(Effect.map((receiver) => receiver.receive(dispatchInteraction(discord, deadline)).pipe(Effect.catchTag('SchemaError', () => Effect.succeed(HttpServerResponse.empty({ status: 400 })))))),
        ),
    );

const layerShardWatchdog = <R = never>(
    options: {
        readonly quietThreshold?: Duration.Input | undefined;
        readonly checkInterval?: Duration.Input | undefined;
        readonly maxDispatchDuration?: Duration.Input | undefined;
        readonly onQuiet?: ((snapshot: Option.Option<WatchdogSnapshot>, quietFor: Duration.Duration) => Effect.Effect<void, never, R>) | undefined;
    } = {},
): Layer.Layer<never, Cause.IllegalArgumentError, DiscordChat.DiscordChat | ChatHandler.ChatHandler | R> =>
    Layer.unwrap(
        Effect.gen(function* () {
            const [quietThreshold, checkInterval, maxDispatchDuration] = yield* Effect.all([
                parseDuration('quietThreshold', options.quietThreshold, DEFAULTS.quietThreshold),
                parseDuration('checkInterval', options.checkInterval, DEFAULTS.checkInterval),
                parseDuration('maxDispatchDuration', options.maxDispatchDuration, DEFAULTS.dispatchBudget),
            ]);
            const snapshotRef = yield* Ref.make<Option.Option<WatchdogSnapshot>>(Option.none());
            const startedAt = yield* DateTime.now;
            const check = Effect.gen(function* () {
                const [now, snapshot] = yield* Effect.all([DateTime.now, Ref.get(snapshotRef)]);
                const reference = Option.match(snapshot, { onNone: () => startedAt, onSome: ({ lastDispatchAt }) => lastDispatchAt });
                const quietFor = DateTime.distance(reference, now);
                if (Duration.isGreaterThanOrEqualTo(quietFor, quietThreshold)) {
                    yield* Effect.logWarning('Discord shard quiet past watchdog threshold').pipe(Effect.annotateLogs({ quietFor: Duration.format(quietFor), threshold: Duration.format(quietThreshold) }));
                    if (options.onQuiet !== undefined) {
                        yield* options.onQuiet(snapshot, quietFor);
                    }
                }
            });
            const watcherLayer = Layer.effectDiscard(check.pipe(Effect.repeat(Schedule.spaced(checkInterval)), Effect.forkScoped));
            const hookLayer = DispatchHook.pipe(
                Effect.map(
                    (innerHook) => (payload: GatewayDispatchPayload, context: DispatchHookContext) =>
                        Effect.gen(function* () {
                            yield* Ref.set(snapshotRef, Option.some({ shard: context.shard, sessionId: context.sessionId, sequence: payload.s, lastDispatchAt: yield* DateTime.now }));
                            const [elapsed] = yield* Effect.timed(innerHook(payload, context));
                            if (Duration.isGreaterThan(elapsed, maxDispatchDuration)) {
                                yield* Effect.logWarning('Discord dispatch hook exceeded heartbeat safety budget').pipe(Effect.annotateLogs({ event: payload.t, elapsed: Duration.format(elapsed), budget: Duration.format(maxDispatchDuration) }));
                            }
                        }),
                ),
                Layer.effect(DispatchHook),
                Layer.provide(DiscordChat.layerDispatchHook),
            );
            return Layer.merge(watcherLayer, hookLayer);
        }),
    );

const layerShardStateStore = (storeId: string): Layer.Layer<ShardStateStore, never, Persistence.BackingPersistence> =>
    Layer.effect(
        ShardStateStore,
        Effect.gen(function* () {
            const store = yield* (yield* Persistence.BackingPersistence).make(storeId);
            const mapError = ChatRuntimeError.of({ _tag: 'StoreFailure' }, storeId);
            const warn =
                <A>(op: string, fallback: A) =>
                (effect: Effect.Effect<A, Persistence.PersistenceError>) =>
                    effect.pipe(
                        Effect.mapError(mapError),
                        Effect.catch((error) => Effect.logWarning(`Discord shard state ${op} failed`, error).pipe(Effect.as(fallback))),
                    );
            return ShardStateStore.of({
                forShard: ([id, count]) => {
                    const key = `shard/${id}/${count}`;
                    return {
                        get: store.get(key).pipe(
                            Effect.map((raw) => Option.flatMap(Option.fromUndefinedOr(raw), Schema.decodeUnknownOption(PersistedShardState))),
                            warn('read', Option.none<ShardState>()),
                        ),
                        set: (state) => store.set(key, state, undefined).pipe(warn<void>('write', undefined)),
                        clear: store.remove(key).pipe(warn<void>('clear', undefined)),
                    };
                },
            });
        }),
    );

const syncCommands = Effect.fn('Discord.syncCommands')(function* (group: ChatInteraction.Group<ChatInteraction.Definition>) {
    const rest = yield* DiscordREST;
    const app = yield* rest.getMyApplication();
    yield* rest.bulkSetApplicationCommands(app.id, [...DiscordChat.commandRequests(group)]);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Discord = {
    fatalCloseCodes: FATAL_CLOSE_CODES,
    isFatalCloseCode: (code: number) => FATAL_CLOSE_CODES.has(code),
    interactionsHandler,
    layerInteractionsWebhook: (options: Parameters<typeof interactionsHandler>[0] & { readonly path: HttpRouter.PathInput }) =>
        interactionsHandler(options).pipe(
            Effect.map((handler) => HttpRouter.add('POST', options.path, handler)),
            Layer.unwrap,
        ),
    layerShardWatchdog,
    layerShardStateStore,
    syncCommands,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Discord };
