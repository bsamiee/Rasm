import { ATTR_ERROR_TYPE, ATTR_RPC_METHOD, ATTR_RPC_STATUS_CODE, ATTR_RPC_SYSTEM_NAME, ERROR_TYPE_VALUE_OTHER, METRIC_RPC_SERVER_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { RPC_SYSTEM_NAME_VALUE_JSONRPC } from '@opentelemetry/semantic-conventions/incubating';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Cause, Clock, type Context, DateTime, Deferred, Duration, Effect, Exit, FiberSet, Function, Layer, Number, Option, RcMap, Record, Redacted, Ref, Result, Schema, Stream, Struct, TxRef, TxSubscriptionRef, UndefinedOr } from 'effect';
import { McpSchema, McpServer } from 'effect/ai';
import { type Aead, SecureRandom } from 'effect/crypto';
import { Jwk } from 'effect/jose';
import { KeyValueStore } from 'effect/persistence';
import { HandleState } from '#/handle-state';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeScheme = Schema.decodeEffect(Schema.String.check(Schema.isPattern(/^[A-Za-z][\d+\-.A-Za-z]*$/v)));
const isCodedError = Schema.is(Schema.Struct({ code: McpSchema.McpErrorBase.fields.code }));
const isErrorResult = Schema.is(Schema.Struct({ isError: Schema.Literal(true) }));

const openServerState = Effect.fnUntraced(function* ({
    name,
    retention,
    endedBefore,
    notices,
    answerWithin,
    reportWithin,
    metrics = {},
}: {
    readonly name: string;
    readonly retention: Duration.Input;
    readonly endedBefore?: DateTime.DateTime | undefined;
    readonly notices: number;
    readonly answerWithin: Duration.Input;
    readonly reportWithin: Duration.Input;
    readonly metrics?: { readonly targets?: number | undefined; readonly boundaries?: OperationMetrics['boundaries'] } | undefined;
}) {
    const { targets = 256, boundaries = { min: '10 millis', max: '5 minutes' } } = metrics;
    const scheme = yield* Effect.mapError(decodeScheme(name), () => new Cause.IllegalArgumentError(`name: ${name} is no URI scheme, use letters, digits, "+", "-" and "." after a letter`));
    const [server, scope, live, random, crypto, draining, persisted, visibility, closing, keyValue] = yield* Effect.all([
        McpServer.McpServer,
        Effect.scope,
        TxSubscriptionRef.make<Record.ReadonlyRecord<string, TxSubscriptionRef.TxSubscriptionRef<HandleState>>>({}),
        SecureRandom.SecureRandom,
        Effect.context<Aead.Aead | SecureRandom.SecureRandom>(),
        Deferred.make<void>(),
        Ref.make(Record.empty<string, (values: Context.Context<never>) => Effect.Effect<Schema.Json>>()),
        Ref.make<Record.ReadonlyRecord<'tools' | 'resources' | 'prompts', Record.ReadonlyRecord<string, boolean>>>({ tools: {}, resources: {}, prompts: {} }),
        Ref.make(false),
        KeyValueStore.KeyValueStore,
    ]);

    // --- [STORE]

    const store = KeyValueStore.prefix(keyValue, `mcp/${scheme}/`);
    const secrets = KeyValueStore.toSchemaStore(store, Jwk.SecretJwk);
    const records = KeyValueStore.toSchemaStore(KeyValueStore.prefix(store, 'handle/'), HandleState.Stored);
    const readable = <A, E, R>(read: Effect.Effect<Option.Option<A>, E | Schema.SchemaError, R>, key: string) => Effect.catchIf(read, Schema.isSchemaError, (error) => Effect.logWarning('stored value unreadable, started empty', Cause.fail(error)).pipe(Effect.annotateLogs({ key }), Effect.as(Option.none<A>())));
    const secret = yield* Effect.flatMap(
        readable(secrets.get('secret'), 'secret'),
        Option.match({
            onSome: (jwk) => Effect.succeed(Redacted.make(jwk)),
            onNone: () =>
                Jwk.generateSecret('dir').pipe(
                    Effect.orDie,
                    Effect.tap((jwk) => Effect.catchTag(secrets.set('secret', Redacted.value(jwk)), 'SchemaError', Effect.die)),
                ),
        }),
    );
    const opened = yield* Clock.currentTimeMillis;
    const lasting = Duration.toMillis(retention);
    const since = Number.max(opened - lasting, UndefinedOr.match(endedBefore, { onUndefined: () => -Infinity, onDefined: DateTime.toEpochMillis }));
    const loaded = yield* Effect.all(Record.fromIterableWith(yield* records.keys, (id) => [id, readable(records.get(id), id)]));
    const [stored, ended] = Record.partition(Record.getSomes(loaded), (body) => (body.used > since ? Result.succeed(body) : Result.fail(body)));
    yield* Effect.forEach(Record.keys(ended), records.remove, { discard: true });
    const last = Record.values(stored).reduce((latest, record) => record.notices.reduce((maximum, notice) => Number.max(maximum, notice.sequence), latest), 0);
    const storedFields = Struct.keys(Struct.omit(HandleState.Stored.fields, ['state', 'running']));
    const isNewest = (id: string, { used }: HandleState) => Effect.map(readable(records.get(id), id), (record) => !Option.exists(record, (latest) => latest.used > used));
    const write = Effect.fnUntraced(
        function* (id: string, state: HandleState) {
            const values = yield* Effect.all(Record.map(yield* Ref.get(persisted), Function.apply(state.values)));
            yield* records.set(id, { ...Struct.pick(state, storedFields), state: { ...state.undecoded, ...values }, running: state.running.map(Struct.pick(['call', 'tool'])) });
        },
        (writing, id, state) =>
            writing.pipe(
                Effect.when(isNewest(id, state)),
                Effect.catchCause((cause) => Effect.logWarning('handle not stored', cause).pipe(Effect.annotateLogs({ handle: id }))),
            ),
        Effect.uninterruptible,
    );

    // --- [HANDLES]

    const handles = yield* RcMap.make({
        lookup: Effect.fnUntraced(function* (id: string) {
            const [state, fibers] = yield* Effect.all([TxSubscriptionRef.make(HandleState.empty), FiberSet.make()]);
            const settle = Effect.flatMap(Effect.all([Ref.get(closing), TxSubscriptionRef.get(state)]), ([ends, current]) => (ends ? write(id, current) : records.remove(id).pipe(Effect.when(isNewest(id, current)), Effect.ignore({ log: 'Warn' }))));
            yield* Effect.acquireRelease(TxSubscriptionRef.update(live, Record.set(id, state)), () => Effect.andThen(TxSubscriptionRef.update(live, Record.remove(id)), settle));
            yield* TxSubscriptionRef.changesStream(state).pipe(
                Stream.prepend([HandleState.empty]),
                Stream.changesWith(HandleState.storesAlike),
                Stream.drop(1),
                Stream.buffer({ capacity: 1, strategy: 'sliding' }),
                Stream.runForEach((next) => write(id, next)),
                Effect.forkScoped({ startImmediately: true }),
            );
            return { id, state, fibers };
        }),
        idleTimeToLive: retention,
    });
    yield* Effect.addFinalizer(() => Ref.set(closing, true));
    yield* Effect.forEach(
        Record.toEntries(stored),
        ([id, storedHandle]) =>
            Effect.gen(function* () {
                const { state } = yield* RcMap.get(handles, id);
                yield* TxSubscriptionRef.set(
                    state,
                    storedHandle.running.reduce<HandleState>((current, each, index) => current.finish(each, Exit.interrupt(), { sequence: last + index + 1, limit: notices }), HandleState.empty.with({ ...Struct.pick(storedHandle, storedFields), undecoded: storedHandle.state })),
                );
                yield* TxSubscriptionRef.get(state).pipe(
                    Effect.delay(storedHandle.used + lasting - opened),
                    Effect.flatMap(({ used }) => (used === storedHandle.used ? RcMap.invalidate(handles, id) : Effect.void)),
                    Effect.forkIn(scope),
                );
            }).pipe(Effect.scoped),
        { discard: true },
    );
    const sequence = yield* TxRef.make(Record.values(stored).reduce((most, { running }) => Number.max(most, last + running.length), last));

    // --- [CALLS]

    const calls = new OperationMetrics({
        name: METRIC_RPC_SERVER_CALL_DURATION,
        boundaries,
        attributes: { [ATTR_RPC_SYSTEM_NAME]: RPC_SYSTEM_NAME_VALUE_JSONRPC },
        cardinalityLimits: { target: targets },
        onSuccess: (value) => (isErrorResult(value) ? { [ATTR_ERROR_TYPE]: ERROR_TYPE_VALUE_OTHER } : {}),
        onFailure: Function.flow(Cause.squash, (error) => (isCodedError(error) ? Struct.Record([ATTR_ERROR_TYPE, ATTR_RPC_STATUS_CODE], String(error.code)) : undefined)),
    });
    yield* Layer.build(McpServer.middleware((effect, { method, target, payload }) => (payload === undefined ? effect : calls.measure(effect, { [ATTR_RPC_METHOD]: method, target })), { global: true }));
    const argument = Schema.Struct({ handle: Schema.optionalKey(Schema.String.annotate({ description: `Handle from a prior result; omit to start one (resets after ${Duration.format(Duration.fromInputUnsafe(retention))} idle)` })) });
    return {
        scheme,
        limit: notices,
        answerWithin,
        reportWithin,
        server,
        scope,
        live,
        handles,
        nextSequence: TxRef.modify(sequence, (count) => [count + 1, count + 1]),
        random,
        crypto,
        key: yield* Effect.orDie(Jwk.importSecret(secret, 'dir')),
        draining,
        persisted,
        visibility,
        argument,
        properties: Record.map(argument.fields, (field) => Schema.toJsonSchemaDocument(field).schema),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openServerState };
