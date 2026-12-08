import { DiscordChat } from '@effect/chat-discord';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Receiver } from '@rasm/webhooks/receiver';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { DispatchHook, type DispatchHookContext, type DispatchHookService } from 'dfx/DiscordGateway/Shard/DispatchHook';
import { type ShardState, ShardStateStore } from 'dfx/DiscordGateway/Shard/StateStore';
import { DiscordREST } from 'dfx/DiscordREST';
import { GatewayCloseCodes, InteractionCallbackTypes, InteractionTypes, make } from 'dfx/types';
import { ByteSize, Cause, Context, DateTime, Duration, Effect, Function, Layer, Option, Predicate, type Redacted, Ref, Schedule, Schema } from 'effect';
import { Chat, type ChatHandler, type ChatInteraction } from 'effect/chat';
import type { Signature } from 'effect/crypto';
import { HttpClient, HttpClientRequest, HttpClientResponse, HttpRouter, HttpServerResponse } from 'effect/http';
import type { Persistence } from 'effect/persistence';
import type { ChatRuntimeError } from '#/errors';
import { BackingStore } from '#/store';

// --- [CONSTANTS] -----------------------------------------------------------------------

const fatalCloseCodes: ReadonlySet<number> = new Set([GatewayCloseCodes.AuthenticationFailed, GatewayCloseCodes.InvalidShard, GatewayCloseCodes.ShardingRequired, GatewayCloseCodes.InvalidAPIVersion, GatewayCloseCodes.InvalidIntents, GatewayCloseCodes.DisallowedIntents]);
const deferredUpdate = HttpServerResponse.jsonUnsafe({ type: InteractionCallbackTypes.DEFERRED_UPDATE_MESSAGE });

// --- [MODELS] --------------------------------------------------------------------------

class PersistedShardState extends Schema.Opaque<PersistedShardState>()(Schema.Struct({ resumeUrl: Schema.String, sequence: Schema.NullOr(Schema.Finite), sessionId: Schema.String })) {}

const interactionEndpoint = Endpoint.make({
    protocol: Scheme.discord,
    payload: Schema.StructWithRest(Schema.Struct({ type: Schema.Finite }), [Schema.JsonObject]),
    handshake: (payload) => (payload.type === InteractionTypes.PING ? HttpServerResponse.jsonUnsafe({ type: InteractionCallbackTypes.PONG }) : undefined),
});

// --- [SERVICES] ------------------------------------------------------------------------

const CaptureSlot = Context.Reference<Option.Option<Ref.Ref<Option.Option<Uint8Array>>>>('@rasm/chat/platforms/discord/CaptureSlot', { defaultValue: Option.none });

const captureHttp = HttpClient.make((request) =>
    CaptureSlot.pipe(
        Effect.flatMap((slot) =>
            Option.all({ ref: slot, body: Option.liftPredicate(request.body, (body) => body._tag === 'Uint8Array') }).pipe(
                Option.map(({ ref, body }) => Ref.set(ref, Option.some(body.body))),
                Effect.transposeOption,
            ),
        ),
        Effect.as(HttpClientResponse.fromWeb(request, new Response(null, { status: 204 }))),
    ),
).pipe(HttpClient.mapRequest(HttpClientRequest.prependUrl('https://discord.com/api/v10')));

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseDuration = (name: string, input: Duration.Input | undefined, fallback: Duration.Duration) =>
    Duration.fromInput(input ?? fallback).pipe(
        Option.filter(Predicate.not(Duration.isNegative)),
        Effect.fromOption(() => new Cause.IllegalArgumentError(`${name} must be a non-negative duration`)),
    );

const warnStoreFailure =
    <A>(op: string, fallback: A) =>
    (effect: Effect.Effect<A, ChatRuntimeError>) =>
        Effect.catch(effect, (error) => Effect.logWarning(`Discord shard state ${op} failed`, error).pipe(Effect.as(fallback)));

const interactionsHandler = (options: { readonly publicKey: Redacted.Redacted<string> | Signature.PublicKey<Signature.Ed25519>; readonly deadline?: Duration.Input | undefined; readonly tolerance?: Duration.Input | undefined; readonly maxBodySize?: ByteSize.Input | undefined }) =>
    Effect.all([
        parseDuration('deadline', options.deadline, Duration.seconds(2)),
        parseDuration('tolerance', options.tolerance, Duration.minutes(5)),
        options.maxBodySize === undefined ? Effect.succeed(ByteSize.mebibytes(1)) : ByteSize.fromInput(options.maxBodySize).pipe(Effect.fromOption(() => new Cause.IllegalArgumentError('maxBodySize must be a valid byte size'))),
        DiscordChat.layer.pipe(
            Layer.provide(Chat.layer),
            Layer.provide(Layer.succeed(HttpClient.HttpClient, captureHttp)),
            Layer.provide(Layer.succeed(DiscordREST, DiscordREST.of({ ...make(captureHttp), withFormData: () => Function.identity, withFiles: () => Function.identity }))),
            Layer.build,
            Effect.scoped,
            Effect.map(Context.get(DiscordChat.DiscordChat)),
        ),
    ]).pipe(
        Effect.flatMap(([deadline, tolerance, maxBodySize, discord]) =>
            Receiver.make({
                endpoint: interactionEndpoint.with({ tolerance, maxBodySize }),
                secrets: [options.publicKey],
            }).pipe(
                Effect.map((receiver) =>
                    receiver
                        .receive(({ event }) =>
                            Option.match(DiscordChat.normalizeInteraction(event), {
                                onNone: () => Effect.succeed(deferredUpdate),
                                onSome: Effect.fnUntraced(function* (normalized) {
                                    const captured = yield* Ref.make(Option.none<Uint8Array>());
                                    yield* discord.interaction(event, { deadline }).pipe(Effect.provideService(CaptureSlot, Option.some(captured)));
                                    return Option.match(yield* Ref.get(captured), {
                                        onSome: (body) => HttpServerResponse.uint8Array(body, { contentType: 'application/json' }),
                                        onNone: () => (normalized._tag === 'ButtonClicked' || normalized._tag === 'SelectChanged' ? deferredUpdate : HttpServerResponse.empty({ status: 503 })),
                                    });
                                }),
                            }),
                        )
                        .pipe(Effect.catchTag('SchemaError', () => Effect.succeed(HttpServerResponse.empty({ status: 400 })))),
                ),
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Discord = {
    fatalCloseCodes,
    interactionsHandler,
    layerInteractionsWebhook: (options: Parameters<typeof interactionsHandler>[0] & { readonly path: HttpRouter.PathInput }) =>
        interactionsHandler(options).pipe(
            Effect.map((handler) => HttpRouter.add('POST', options.path, handler)),
            Layer.unwrap,
        ),
    layerShardWatchdog: <R = never>(
        options: {
            readonly quietThreshold?: Duration.Input | undefined;
            readonly checkInterval?: Duration.Input | undefined;
            readonly maxDispatchDuration?: Duration.Input | undefined;
            readonly onQuiet?: ((snapshot: Option.Option<DispatchHookContext & { readonly sequence: ShardState['sequence']; readonly lastDispatchAt: DateTime.Utc }>, quietFor: Duration.Duration) => Effect.Effect<void, never, R>) | undefined;
        } = {},
    ): Layer.Layer<never, Cause.IllegalArgumentError, DiscordChat.DiscordChat | ChatHandler.ChatHandler | R> =>
        Layer.unwrap(
            Effect.gen(function* () {
                const [quietThreshold, checkInterval, maxDispatchDuration] = yield* Effect.all([
                    parseDuration('quietThreshold', options.quietThreshold, Duration.seconds(90)),
                    parseDuration('checkInterval', options.checkInterval, Duration.seconds(15)),
                    parseDuration('maxDispatchDuration', options.maxDispatchDuration, Duration.seconds(30)),
                ]);
                const snapshotRef = yield* Ref.make<Parameters<NonNullable<typeof options.onQuiet>>[0]>(Option.none());
                const startedAt = yield* DateTime.now;
                const check = Effect.gen(function* () {
                    const [now, snapshot] = yield* Effect.all([DateTime.now, Ref.get(snapshotRef)]);
                    const quietFor = snapshot.pipe(Option.match({ onNone: () => startedAt, onSome: ({ lastDispatchAt }) => lastDispatchAt }), DateTime.distance(now));
                    yield* Effect.logWarning('Discord shard quiet past watchdog threshold').pipe(
                        Effect.annotateLogs({ quietFor: Duration.format(quietFor), threshold: Duration.format(quietThreshold) }),
                        Effect.andThen(
                            Option.fromUndefinedOr(options.onQuiet).pipe(
                                Option.map((onQuiet) => onQuiet(snapshot, quietFor)),
                                Effect.transposeOption,
                            ),
                        ),
                        Effect.when(quietFor.pipe(Duration.isGreaterThanOrEqualTo(quietThreshold), Effect.succeed)),
                    );
                });
                return Layer.merge(
                    check.pipe(Effect.repeat(Schedule.spaced(checkInterval)), Effect.forkScoped, Layer.effectDiscard),
                    DispatchHook.pipe(
                        Effect.map(
                            (innerHook): DispatchHookService =>
                                (payload, context) =>
                                    Effect.gen(function* () {
                                        yield* Ref.set(snapshotRef, Option.some({ shard: context.shard, sessionId: context.sessionId, sequence: payload.s, lastDispatchAt: yield* DateTime.now }));
                                        const [elapsed] = yield* Effect.timed(innerHook(payload, context));
                                        yield* Effect.logWarning('Discord dispatch hook exceeded heartbeat safety budget').pipe(
                                            Effect.annotateLogs({ event: payload.t, elapsed: Duration.format(elapsed), budget: Duration.format(maxDispatchDuration) }),
                                            Effect.when(elapsed.pipe(Duration.isGreaterThan(maxDispatchDuration), Effect.succeed)),
                                        );
                                    }),
                        ),
                        Layer.effect(DispatchHook),
                        Layer.provide(DiscordChat.layerDispatchHook),
                    ),
                );
            }),
        ),
    layerShardStateStore: (storeId: string): Layer.Layer<ShardStateStore, never, Persistence.BackingPersistence> =>
        BackingStore.open(storeId, PersistedShardState).pipe(
            Effect.map((store) =>
                ShardStateStore.of({
                    forShard: ([id, count]) => {
                        const key = `shard/${id}/${count}`;
                        return {
                            get: store.get(key).pipe(warnStoreFailure('read', Option.none<ShardState>())),
                            set: (state) => store.set(key, state).pipe(warnStoreFailure<void>('write', undefined)),
                            clear: store.remove(key).pipe(warnStoreFailure<void>('clear', undefined)),
                        };
                    },
                }),
            ),
            Layer.effect(ShardStateStore),
        ),
    syncCommands: Effect.fn('Discord.syncCommands')(function* (group: ChatInteraction.Group<ChatInteraction.Definition>) {
        const rest = yield* DiscordREST;
        yield* rest.bulkSetApplicationCommands((yield* rest.getMyApplication()).id, [...DiscordChat.commandRequests(group)]);
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Discord };
