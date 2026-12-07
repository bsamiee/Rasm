import { DiscordChat } from '@effect/chat-discord';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Receiver } from '@rasm/webhooks/receiver';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { DispatchHook, type DispatchHookContext, type DispatchHookService } from 'dfx/DiscordGateway/Shard/DispatchHook';
import { type ShardState, ShardStateStore } from 'dfx/DiscordGateway/Shard/StateStore';
import { DiscordREST } from 'dfx/DiscordREST';
import * as DiscordTypes from 'dfx/types';
import { ByteSize, Cause, Context, DateTime, Duration, Effect, Function, Layer, Option, Predicate, type Redacted, Ref, Schedule, Schema } from 'effect';
import { Chat, type ChatHandler, type ChatInteraction } from 'effect/chat';
import type { Signature } from 'effect/crypto';
import { HttpClient, HttpClientRequest, HttpClientResponse, HttpRouter, HttpServerResponse } from 'effect/http';
import type { Persistence } from 'effect/persistence';
import type { ChatRuntimeError } from '#/error';
import { BackingStore } from '#/store';

// --- [TYPES] ---------------------------------------------------------------------------

interface WatchdogSnapshot extends DispatchHookContext {
    readonly sequence: ShardState['sequence'];
    readonly lastDispatchAt: DateTime.Utc;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULTS = { deadline: Duration.seconds(2), tolerance: Duration.minutes(5), maxBodySize: ByteSize.mebibytes(1), quietThreshold: Duration.seconds(90), checkInterval: Duration.seconds(15), dispatchBudget: Duration.seconds(30) } as const;
const FATAL_CLOSE_CODES: ReadonlySet<number> = new Set([
    DiscordTypes.GatewayCloseCodes.AuthenticationFailed,
    DiscordTypes.GatewayCloseCodes.InvalidShard,
    DiscordTypes.GatewayCloseCodes.ShardingRequired,
    DiscordTypes.GatewayCloseCodes.InvalidAPIVersion,
    DiscordTypes.GatewayCloseCodes.InvalidIntents,
    DiscordTypes.GatewayCloseCodes.DisallowedIntents,
]);
const DEFERRED_UPDATE = HttpServerResponse.jsonUnsafe({ type: DiscordTypes.InteractionCallbackTypes.DEFERRED_UPDATE_MESSAGE });

// --- [MODELS] --------------------------------------------------------------------------

class PersistedShardState extends Schema.Opaque<PersistedShardState>()(Schema.Struct({ resumeUrl: Schema.String, sequence: Schema.NullOr(Schema.Finite), sessionId: Schema.String })) {}

const interactionEndpoint = Endpoint.make({
    protocol: Scheme.discord,
    payload: Schema.StructWithRest(Schema.Struct({ type: Schema.Finite }), [Schema.JsonObject]),
    handshake: (payload) => (payload.type === DiscordTypes.InteractionTypes.PING ? HttpServerResponse.jsonUnsafe({ type: DiscordTypes.InteractionCallbackTypes.PONG }) : undefined),
});

// --- [SERVICES] ------------------------------------------------------------------------

const CaptureSlot = Context.Reference<Option.Option<Ref.Ref<Option.Option<Uint8Array>>>>('@rasm/chat/platforms/discord/CaptureSlot', { defaultValue: Option.none });

const captureHttp = HttpClient.make((request) =>
    Effect.gen(function* () {
        const slot = yield* CaptureSlot;
        yield* slot.pipe(
            Option.match({
                onNone: () => Effect.void,
                onSome: (ref) => (request.body._tag === 'Uint8Array' ? Ref.set(ref, Option.some(request.body.body)) : Effect.void),
            }),
        );
        return HttpClientResponse.fromWeb(request, new Response(null, { status: 204 }));
    }),
).pipe(HttpClient.mapRequest(HttpClientRequest.prependUrl('https://discord.com/api/v10')));

const buildInteractionAdapter = DiscordChat.layer.pipe(
    Layer.provide(Chat.layer),
    Layer.provide(Layer.succeed(HttpClient.HttpClient, captureHttp)),
    Layer.provide(Layer.succeed(DiscordREST, DiscordREST.of({ ...DiscordTypes.make(captureHttp), withFormData: () => Function.identity, withFiles: () => Function.identity }))),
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
        return yield* Option.match(DiscordChat.normalizeInteraction(event), {
            onNone: () => Effect.succeed(DEFERRED_UPDATE),
            onSome: Effect.fnUntraced(function* (normalized) {
                const captured = yield* Ref.make(Option.none<Uint8Array>());
                yield* discord.interaction(event, { deadline }).pipe(Effect.provideService(CaptureSlot, Option.some(captured)));
                return Option.match(yield* Ref.get(captured), {
                    onSome: (body) => HttpServerResponse.uint8Array(body, { contentType: 'application/json' }),
                    onNone: () => (normalized._tag === 'ButtonClicked' || normalized._tag === 'SelectChanged' ? DEFERRED_UPDATE : HttpServerResponse.empty({ status: 503 })),
                });
            }),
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
                yield* Duration.isGreaterThanOrEqualTo(quietFor, quietThreshold)
                    ? Effect.logWarning('Discord shard quiet past watchdog threshold').pipe(Effect.annotateLogs({ quietFor: Duration.format(quietFor), threshold: Duration.format(quietThreshold) }), Effect.andThen(options.onQuiet === undefined ? Effect.void : options.onQuiet(snapshot, quietFor)))
                    : Effect.void;
            });
            const watcherLayer = Layer.effectDiscard(check.pipe(Effect.repeat(Schedule.spaced(checkInterval)), Effect.forkScoped));
            const hookLayer = DispatchHook.pipe(
                Effect.map(
                    (innerHook): DispatchHookService =>
                        (payload, context) =>
                            Effect.gen(function* () {
                                yield* Ref.set(snapshotRef, Option.some({ shard: context.shard, sessionId: context.sessionId, sequence: payload.s, lastDispatchAt: yield* DateTime.now }));
                                const [elapsed] = yield* Effect.timed(innerHook(payload, context));
                                yield* Duration.isGreaterThan(elapsed, maxDispatchDuration) ? Effect.logWarning('Discord dispatch hook exceeded heartbeat safety budget').pipe(Effect.annotateLogs({ event: payload.t, elapsed: Duration.format(elapsed), budget: Duration.format(maxDispatchDuration) })) : Effect.void;
                            }),
                ),
                Layer.effect(DispatchHook),
                Layer.provide(DiscordChat.layerDispatchHook),
            );
            return Layer.merge(watcherLayer, hookLayer);
        }),
    );

const warnStoreFailure =
    <A>(op: string, fallback: A) =>
    (effect: Effect.Effect<A, ChatRuntimeError>) =>
        Effect.catch(effect, (error) => Effect.logWarning(`Discord shard state ${op} failed`, error).pipe(Effect.as(fallback)));

const layerShardStateStore = (storeId: string): Layer.Layer<ShardStateStore, never, Persistence.BackingPersistence> =>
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
