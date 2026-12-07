import { DiscordChat } from '@effect/chat-discord';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { DispatchHook, type DispatchHookContext } from 'dfx/DiscordGateway/Shard/DispatchHook';
import { type ShardState, ShardStateStore } from 'dfx/DiscordGateway/Shard/StateStore';
import type { GatewayDispatchPayload } from 'dfx/types';
import { ByteSize, Cause, DateTime, Duration, Effect, Layer, Match, Option, type Redacted, Ref, Result, Schedule, Schema } from 'effect';
import { type ChatHandler, ChatInteraction, type ChatUi } from 'effect/chat';
import type { CryptoError, Signature } from 'effect/crypto';
import type { EncodingError } from 'effect/encoding';
import { HttpRouter, type HttpServerError, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { Persistence } from 'effect/persistence';
import { ChatRuntimeError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type DiscordPublicKey = Redacted.Redacted<string> | Signature.PublicKey<Signature.Ed25519>;

interface InteractionsEndpointOptions {
    readonly path: HttpRouter.PathInput;
    readonly publicKey: DiscordPublicKey;
    readonly deadline?: Duration.Input | undefined;
    readonly tolerance?: Duration.Input | undefined;
    readonly maxBodySize?: ByteSize.Input | undefined;
}

interface ShardWatchdogSnapshot {
    readonly shard: readonly [id: number, count: number];
    readonly sessionId: string;
    readonly sequence: number | null;
    readonly lastDispatchAt: DateTime.Utc;
}

interface ShardWatchdogOptions<R = never> {
    readonly quietThreshold?: Duration.Input | undefined;
    readonly checkInterval?: Duration.Input | undefined;
    readonly maxDispatchDuration?: Duration.Input | undefined;
    readonly onQuiet?: ((snapshot: Option.Option<ShardWatchdogSnapshot>, quietFor: Duration.Duration) => Effect.Effect<void, never, R>) | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CUSTOM_ID_JOIN = '\u241F';
const MAX_CONTENT_CODE_POINTS = 2000;
const MAX_ACTIONS_PER_MESSAGE = 25;
const MAX_ACTION_ROWS = 5;
const MAX_BUTTONS_PER_ROW = 5;
const MAX_ACTION_DATA_LENGTH = 99;
const MAX_MODAL_FIELDS = 5;
const MAX_MODAL_TITLE_LENGTH = 45;
const MAX_MODAL_LABEL_LENGTH = 45;
const DEFAULT_INTERACTION_DEADLINE = Duration.seconds(2);
const DEFAULT_SIGNATURE_TOLERANCE = Duration.minutes(5);
const DEFAULT_MAX_BODY_SIZE = ByteSize.mebibytes(1);
const DEFAULT_WATCHDOG_QUIET_THRESHOLD = Duration.seconds(90);
const DEFAULT_WATCHDOG_CHECK_INTERVAL = Duration.seconds(15);
const DEFAULT_DISPATCH_BUDGET = Duration.seconds(30);

const DISCORD_CALLBACK = {
    pong: 1,
    channelMessageWithSource: 4,
    deferredChannelMessageWithSource: 5,
    deferredUpdateMessage: 6,
    modal: 9,
} as const;

const DISCORD_FLAGS = {
    suppressEmbeds: 1 << 2,
    ephemeral: 1 << 6,
} as const;

const FATAL_GATEWAY_CLOSE_CODES: ReadonlySet<number> = new Set([4004, 4010, 4011, 4012, 4013, 4014]);

// --- [MODELS] --------------------------------------------------------------------------

const JsonBody = Schema.fromJsonString(Schema.Unknown);

const InteractionEnvelope = Schema.Struct({
    type: Schema.Finite,
});

const PersistedShardState = Schema.Struct({
    resumeUrl: Schema.String,
    sequence: Schema.NullOr(Schema.Finite),
    sessionId: Schema.String,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const codePoints = (text: string): number => {
    let count = 0;
    for (const _ of text) {
        count += 1;
    }
    return count;
};

const cutCodePoints = (text: string, max: number): string => {
    const parts: string[] = [];
    for (const char of text) {
        if (parts.length >= max) {
            break;
        }
        parts.push(char);
    }
    return parts.join('');
};

const escapeMarkdownPlain = (text: string): string => text.replaceAll(/[!-/:-@[-`{-~]/gu, String.raw`\$&`);

const formatCustomId = (id: string, value: string | undefined): string => (value === undefined ? id : `${id}${CUSTOM_ID_JOIN}${value}`);

const buttonStyleNumber = (style: ChatUi.ButtonStyle | undefined): number => {
    if (style === 'primary') {
        return 1;
    }
    return style === 'danger' ? 4 : 2;
};

const encodeButtonComponent = (action: ChatUi.Button | ChatUi.LinkButton): Result.Result<Record<string, unknown>, string> => {
    if (action._tag === 'LinkButton') {
        return Result.succeed({ type: 2, style: 5, label: action.label, url: action.url });
    }
    if (action.id.includes(CUSTOM_ID_JOIN)) {
        return Result.fail('invalid_action_id');
    }
    if (codePoints(action.id) + codePoints(action.value ?? '') > MAX_ACTION_DATA_LENGTH) {
        return Result.fail('action_data_too_long');
    }
    return Result.succeed({ type: 2, style: buttonStyleNumber(action.style), label: action.label, custom_id: formatCustomId(action.id, action.value) });
};

const encodeActionRows = (actions: readonly ChatUi.Action[]): Result.Result<readonly Record<string, unknown>[], string> => {
    if (actions.length > MAX_ACTIONS_PER_MESSAGE) {
        return Result.fail('too_many_actions');
    }
    const rows: Record<string, unknown>[] = [];
    let currentRow: Record<string, unknown>[] = [];
    for (const action of actions) {
        if (action._tag === 'Select') {
            const idLen = codePoints(action.id);
            if (action.options.some((option) => idLen + codePoints(option.value) > MAX_ACTION_DATA_LENGTH)) {
                return Result.fail('action_data_too_long');
            }
            currentRow = [];
            rows.push({
                type: 1,
                components: [
                    {
                        type: 3,
                        custom_id: action.id,
                        ...(action.placeholder === undefined ? {} : { placeholder: action.placeholder }),
                        options: action.options.map((option) => ({
                            label: option.label,
                            value: option.value,
                            ...(option.value === action.selected ? { default: true } : {}),
                        })),
                        min_values: 1,
                        max_values: 1,
                    },
                ],
            });
        } else {
            const button = encodeButtonComponent(action);
            if (Result.isFailure(button)) {
                return Result.fail(button.failure);
            }
            if (currentRow.length === 0 || currentRow.length === MAX_BUTTONS_PER_ROW) {
                currentRow = [button.success];
                rows.push({ type: 1, components: currentRow });
            } else {
                currentRow.push(button.success);
            }
        }
    }
    return rows.length > MAX_ACTION_ROWS ? Result.fail('too_many_actions') : Result.succeed(rows);
};

const encodeModalElement = (element: ChatUi.ModalElement): Result.Result<Record<string, unknown>, string> => {
    if (element._tag === 'Text') {
        return Result.succeed({ type: 10, content: escapeMarkdownPlain(element.text) });
    }
    if (codePoints(element.label) > MAX_MODAL_LABEL_LENGTH) {
        return Result.fail('label_too_long');
    }
    const required = element.optional !== true;
    return Result.succeed({
        type: 18,
        label: element.label,
        component:
            element._tag === 'TextInput'
                ? {
                      type: 4,
                      custom_id: element.id,
                      style: element.multiline === true ? 2 : 1,
                      required,
                      ...(element.placeholder === undefined ? {} : { placeholder: element.placeholder }),
                      ...(element.initial === undefined ? {} : { value: element.initial }),
                      ...(element.minLength === undefined ? {} : { min_length: element.minLength }),
                      ...(element.maxLength === undefined ? {} : { max_length: element.maxLength }),
                  }
                : {
                      type: 3,
                      custom_id: element.id,
                      required,
                      min_values: required ? 1 : 0,
                      max_values: 1,
                      ...(element.placeholder === undefined ? {} : { placeholder: element.placeholder }),
                      options: element.options.map((option) => ({
                          label: option.label,
                          value: option.value,
                          ...(option.value === element.initial ? { default: true } : {}),
                      })),
                  },
    });
};

const encodeModalData = (modal: ChatUi.Modal): Result.Result<Record<string, unknown>, string> => {
    if (modal.id.includes(CUSTOM_ID_JOIN)) {
        return Result.fail('invalid_modal_id');
    }
    if (codePoints(modal.id) + codePoints(modal.metadata ?? '') > MAX_ACTION_DATA_LENGTH) {
        return Result.fail('modal_metadata_too_long');
    }
    if (modal.elements.length > MAX_MODAL_FIELDS) {
        return Result.fail('too_many_fields');
    }
    if (codePoints(modal.title) > MAX_MODAL_TITLE_LENGTH) {
        return Result.fail('title_too_long');
    }
    const components: Record<string, unknown>[] = [];
    for (const element of modal.elements) {
        const encoded = encodeModalElement(element);
        if (Result.isFailure(encoded)) {
            return Result.fail(encoded.failure);
        }
        components.push(encoded.success);
    }
    return Result.succeed({ custom_id: formatCustomId(modal.id, modal.metadata), title: modal.title, components });
};

const buildRespondCallback = (reply: ChatInteraction.Respond): Result.Result<Record<string, unknown>, string> => {
    if (codePoints(reply.markdown) > MAX_CONTENT_CODE_POINTS) {
        return Result.fail('message_too_long');
    }
    const components = reply.actions === undefined || reply.actions.length === 0 ? Result.succeed<readonly Record<string, unknown>[] | undefined>(undefined) : encodeActionRows(reply.actions);
    if (Result.isFailure(components)) {
        return Result.fail(components.failure);
    }
    const flags = DISCORD_FLAGS.suppressEmbeds | (reply.visibility === 'ephemeral' ? DISCORD_FLAGS.ephemeral : 0);
    return Result.succeed({
        type: DISCORD_CALLBACK.channelMessageWithSource,
        data: {
            content: reply.markdown,
            allowed_mentions: { parse: [] },
            flags,
            ...(components.success === undefined ? {} : { components: components.success }),
        },
    });
};

const encodeInteractionReply = (event: ChatInteraction.Interaction, reply: ChatInteraction.ClickReply | ChatInteraction.SubmitReply | ChatInteraction.CommandReply | ChatInteraction.Late): Effect.Effect<HttpServerResponse.HttpServerResponse, never, ChatInteraction.Handler> => {
    if (Schema.is(ChatInteraction.Late)(reply)) {
        return event._tag === 'ButtonClicked' || event._tag === 'SelectChanged' ? Effect.succeed(HttpServerResponse.jsonUnsafe({ type: DISCORD_CALLBACK.deferredUpdateMessage })) : Effect.succeed(HttpServerResponse.empty({ status: 503 }));
    }
    return Match.valueTags(reply, {
        Ack: () => Effect.succeed(HttpServerResponse.jsonUnsafe({ type: DISCORD_CALLBACK.deferredUpdateMessage })),
        Close: () => Effect.succeed(HttpServerResponse.jsonUnsafe({ type: DISCORD_CALLBACK.deferredUpdateMessage })),
        Defer: ({ visibility }) =>
            Effect.succeed(
                HttpServerResponse.jsonUnsafe({
                    type: DISCORD_CALLBACK.deferredChannelMessageWithSource,
                    ...(visibility === 'ephemeral' ? { data: { flags: DISCORD_FLAGS.ephemeral } } : {}),
                }),
            ),
        Errors: ({ errors }) => {
            const content = cutCodePoints(
                Object.values(errors)
                    .map((message) => `- ${escapeMarkdownPlain(message)}`)
                    .join('\n'),
                MAX_CONTENT_CODE_POINTS,
            );
            return Effect.succeed(
                HttpServerResponse.jsonUnsafe({
                    type: DISCORD_CALLBACK.channelMessageWithSource,
                    data: { content, allowed_mentions: { parse: [] }, flags: DISCORD_FLAGS.ephemeral },
                }),
            );
        },
        OpenModal: ({ modal }) => {
            const encoded = encodeModalData(modal);
            if (Result.isSuccess(encoded)) {
                return Effect.succeed(HttpServerResponse.jsonUnsafe({ type: DISCORD_CALLBACK.modal, data: encoded.success }));
            }
            return Effect.logWarning('Discord modal reply refused', { detail: encoded.failure }).pipe(Effect.andThen(Effect.succeed(HttpServerResponse.jsonUnsafe({ type: DISCORD_CALLBACK.deferredUpdateMessage }))));
        },
        Respond: (respond) => {
            const encoded = buildRespondCallback(respond);
            if (Result.isSuccess(encoded)) {
                return Effect.succeed(HttpServerResponse.jsonUnsafe(encoded.success));
            }
            return Effect.logWarning('Discord command response refused', { detail: encoded.failure }).pipe(Effect.andThen(Effect.succeed(HttpServerResponse.empty({ status: 400 }))));
        },
    });
};

const isFatalCloseCode = (code: number): boolean => FATAL_GATEWAY_CLOSE_CODES.has(code);

const resolveMaxBodySize = (input: ByteSize.Input | undefined): Effect.Effect<ByteSize.ByteSize, Cause.IllegalArgumentError> =>
    input === undefined ? Effect.succeed(DEFAULT_MAX_BODY_SIZE) : ByteSize.fromInput(input).pipe(Effect.fromOption(() => new Cause.IllegalArgumentError('maxBodySize must be a valid byte size')));

const interactionsHandler = (
    options: Omit<InteractionsEndpointOptions, 'path'>,
): Effect.Effect<Effect.Effect<HttpServerResponse.HttpServerResponse, HttpServerError.HttpServerError, HttpServerRequest.HttpServerRequest | ChatInteraction.Handler>, CryptoError.CryptoError | EncodingError.EncodingError | Cause.IllegalArgumentError, Signature.Signature> => {
    const decoder = new TextDecoder('utf-8');
    return Effect.all([
        Scheme.discord.loadKey(options.publicKey),
        Duration.fromInput(options.deadline ?? DEFAULT_INTERACTION_DEADLINE).pipe(Effect.fromOption(() => new Cause.IllegalArgumentError('deadline must be a valid duration'))),
        Duration.fromInput(options.tolerance ?? DEFAULT_SIGNATURE_TOLERANCE).pipe(Effect.fromOption(() => new Cause.IllegalArgumentError('tolerance must be a valid duration'))),
        resolveMaxBodySize(options.maxBodySize),
    ]).pipe(
        Effect.map(([key, deadline, tolerance, maxBodySize]) =>
            Effect.gen(function* () {
                const request = yield* HttpServerRequest.HttpServerRequest;
                const rawBody = yield* Effect.provideService(request.arrayBuffer, HttpServerRequest.MaxBodySize, maxBodySize).pipe(
                    Effect.map((buffer) => new Uint8Array(buffer)),
                    Effect.option,
                );
                if (Option.isNone(rawBody)) {
                    return HttpServerResponse.empty({ status: 413 });
                }
                const now = yield* DateTime.now;
                const verified = yield* Scheme.discord
                    .verifyMessage([key], {
                        method: request.method,
                        url: request.originalUrl,
                        headers: request.headers,
                        body: rawBody.value,
                        now,
                        tolerance,
                    })
                    .pipe(Effect.result);
                if (Result.isFailure(verified)) {
                    return HttpServerResponse.empty({ status: 401 });
                }
                const parsed = Schema.decodeOption(JsonBody)(decoder.decode(rawBody.value));
                if (Option.isNone(parsed)) {
                    return HttpServerResponse.empty({ status: 400 });
                }
                const envelope = Schema.decodeUnknownOption(InteractionEnvelope)(parsed.value);
                if (Option.isSome(envelope) && envelope.value.type === DISCORD_CALLBACK.pong) {
                    return HttpServerResponse.jsonUnsafe({ type: DISCORD_CALLBACK.pong });
                }
                const interaction = DiscordChat.normalizeInteraction(parsed.value);
                if (Option.isNone(interaction)) {
                    return HttpServerResponse.jsonUnsafe({ type: DISCORD_CALLBACK.deferredUpdateMessage });
                }
                const reply = yield* ChatInteraction.handle(interaction.value, deadline);
                return yield* encodeInteractionReply(interaction.value, reply);
            }),
        ),
    );
};

const layerInteractionsWebhook = (options: InteractionsEndpointOptions) =>
    interactionsHandler(options).pipe(
        Effect.map((handler) => HttpRouter.add('POST', options.path, handler)),
        Layer.unwrap,
    );

const layerShardWatchdog = <R = never>(options: ShardWatchdogOptions<R> = {}): Layer.Layer<never, Cause.IllegalArgumentError, DiscordChat.DiscordChat | ChatHandler.ChatHandler | R> =>
    Layer.unwrap(
        Effect.gen(function* () {
            const quietThreshold = yield* Duration.fromInput(options.quietThreshold ?? DEFAULT_WATCHDOG_QUIET_THRESHOLD).pipe(Effect.fromOption(() => new Cause.IllegalArgumentError('quietThreshold must be a valid duration')));
            const checkInterval = yield* Duration.fromInput(options.checkInterval ?? DEFAULT_WATCHDOG_CHECK_INTERVAL).pipe(Effect.fromOption(() => new Cause.IllegalArgumentError('checkInterval must be a valid duration')));
            const maxDispatchDuration = yield* Duration.fromInput(options.maxDispatchDuration ?? DEFAULT_DISPATCH_BUDGET).pipe(Effect.fromOption(() => new Cause.IllegalArgumentError('maxDispatchDuration must be a valid duration')));
            const snapshotRef = yield* Ref.make<Option.Option<ShardWatchdogSnapshot>>(Option.none());
            const startedAt = yield* DateTime.now;
            const check = Effect.gen(function* () {
                const now = yield* DateTime.now;
                const snapshot = yield* Ref.get(snapshotRef);
                const referenceTime = Option.match(snapshot, { onNone: () => startedAt, onSome: ({ lastDispatchAt }) => lastDispatchAt });
                const quietFor = DateTime.distance(referenceTime, now);
                if (Duration.isGreaterThanOrEqualTo(quietFor, quietThreshold)) {
                    yield* Effect.logWarning('Discord shard quiet past watchdog threshold', {
                        quietFor: Duration.format(quietFor),
                        threshold: Duration.format(quietThreshold),
                    });
                    if (options.onQuiet !== undefined) {
                        yield* options.onQuiet(snapshot, quietFor);
                    }
                }
            });
            const watcherLayer = Layer.effectDiscard(check.pipe(Effect.repeat(Schedule.spaced(checkInterval)), Effect.forkScoped));
            const hookLayer = Layer.effect(
                DispatchHook,
                Effect.gen(function* () {
                    const innerHook = yield* DispatchHook;
                    return (payload: GatewayDispatchPayload, context: DispatchHookContext) =>
                        Effect.gen(function* () {
                            const receivedAt = yield* DateTime.now;
                            yield* Ref.set(
                                snapshotRef,
                                Option.some({
                                    shard: context.shard,
                                    sessionId: context.sessionId,
                                    sequence: payload.s,
                                    lastDispatchAt: receivedAt,
                                }),
                            );
                            const [elapsed] = yield* Effect.timed(innerHook(payload, context));
                            if (Duration.isGreaterThan(elapsed, maxDispatchDuration)) {
                                yield* Effect.logWarning('Discord dispatch hook exceeded heartbeat safety budget', {
                                    event: payload.t,
                                    elapsed: Duration.format(elapsed),
                                    budget: Duration.format(maxDispatchDuration),
                                });
                            }
                        });
                }),
            ).pipe(Layer.provide(DiscordChat.layerDispatchHook));
            return Layer.merge(watcherLayer, hookLayer);
        }),
    );

const layerShardStateStore = (storeId: string): Layer.Layer<ShardStateStore, never, Persistence.BackingPersistence> =>
    Layer.effect(
        ShardStateStore,
        Effect.gen(function* () {
            const store = yield* (yield* Persistence.BackingPersistence).make(storeId);
            const mapError = ChatRuntimeError.of({ _tag: 'StoreFailure' }, storeId);
            return ShardStateStore.of({
                forShard: ([id, count]) => {
                    const key = `shard/${id}/${count}`;
                    return {
                        get: store.get(key).pipe(
                            Effect.mapBoth({
                                onSuccess: (raw) => Option.flatMap(Option.fromUndefinedOr(raw), Schema.decodeUnknownOption(PersistedShardState)),
                                onFailure: mapError,
                            }),
                            Effect.catch((error) => Effect.logWarning('Discord shard state read failed', error).pipe(Effect.as(Option.none<ShardState>()))),
                        ),
                        set: (state) =>
                            store.set(key, state, undefined).pipe(
                                Effect.mapError(mapError),
                                Effect.catch((error) => Effect.logWarning('Discord shard state write failed', error)),
                            ),
                        clear: store.remove(key).pipe(
                            Effect.mapError(mapError),
                            Effect.catch((error) => Effect.logWarning('Discord shard state clear failed', error)),
                        ),
                    };
                },
            });
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Discord = {
    fatalCloseCodes: FATAL_GATEWAY_CLOSE_CODES,
    isFatalCloseCode,
    interactionsHandler,
    layerInteractionsWebhook,
    layerShardWatchdog,
    layerShardStateStore,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Discord, type DiscordPublicKey, type InteractionsEndpointOptions, type ShardWatchdogOptions, type ShardWatchdogSnapshot };
