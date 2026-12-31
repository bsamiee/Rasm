import { Cause, Clock, Context, Duration, Effect, Layer, Option, Random, Ref, Schedule, Schema, type Scope } from 'effect';
import { ModError } from '#/errors';
import { Engine } from '#/session/engine';

// --- [VALUES] --------------------------------------------------------------------------

const BACKOFF = Schedule.modifyDelay(Schedule.forever, ({ elapsed }) => Effect.map(Random.next, (share) => Duration.millis(elapsed * share)));

// --- [TYPES] ---------------------------------------------------------------------------

const Lease = Schema.Struct({ owner: Schema.String, expiresAtMs: Schema.Finite });

class Store extends Context.Service<Store>()('@rasm/claude-mods/session/store', {
    make: Engine.useSync(({ store }) => {
        const codec = <A, I>(key: string, schema: Schema.Codec<A, I>) => {
            const json = Schema.toCodecJson(schema);
            const invalid = (error: Schema.SchemaError) => ModError.of({ _tag: 'InvalidReply', detail: error.message }, key, error);
            return { decode: (value: unknown) => Option.fromUndefinedOr(value).pipe(Option.map(Schema.decodeUnknownEffect(json)), Effect.transposeOption, Effect.mapError(invalid)), encode: (value: A) => Effect.mapError(Schema.encodeEffect(json)(value), invalid) };
        };

        return {
            get: <A, I>(key: string, schema: Schema.Codec<A, I>): Effect.Effect<Option.Option<A>, ModError> => Effect.flatMap(store.get(key), codec(key, schema).decode),
            set: <A, I>(key: string, schema: Schema.Codec<A, I>, value: NoInfer<A>): Effect.Effect<void, ModError> => Effect.flatMap(codec(key, schema).encode(value), (encoded) => store.set(key, encoded)),
            update: <A, I>(key: string, schema: Schema.Codec<A, I>, change: (current: Option.Option<A>) => Option.Option<A>, backoff: Schedule.Schedule<unknown, ModError> = BACKOFF): Effect.Effect<Option.Option<A>, ModError> => {
                const { decode, encode } = codec(key, schema);
                return Effect.gen(function* () {
                    const { value, version } = yield* store.get(key, { isVersioned: true });
                    return yield* change(yield* decode(value)).pipe(
                        Option.map(
                            Effect.fnUntraced(function* (next: A) {
                                const encoded = yield* encode(next);
                                const { isSet } = yield* Effect.uninterruptible(store.set(key, encoded, { ifVersion: version }));
                                return yield* isSet ? Effect.succeed(next) : ModError.of({ _tag: 'Conflict', owner: key }, key);
                            }),
                        ),
                        Effect.transposeOption,
                    );
                }).pipe(Effect.retry({ schedule: backoff, while: ({ reason }) => reason._tag === 'Conflict' }));
            },
            lock: Effect.fnUntraced(function* (key: string, { owner, ttl, isAlive = () => Effect.succeed(true) }: { readonly owner: string; readonly ttl: Duration.Input; readonly isAlive?: (owner: string) => Effect.Effect<boolean> }): Effect.fn.Return<boolean, ModError, Scope.Scope> {
                const lease = (ifVersion: number) => Effect.flatMap(Clock.currentTimeMillis, (now) => store.set(key, { owner, expiresAtMs: now + Duration.toMillis(ttl) }, { ifVersion }));
                const lastWrite = yield* Effect.acquireRelease(
                    Effect.gen(function* () {
                        const [now, { value, version }] = yield* Effect.all([Clock.currentTimeMillis, store.get(key, { isVersioned: true })]);
                        const holder = Option.filter(decodeLease(value), ({ expiresAtMs }) => expiresAtMs > now);
                        const isHeld = yield* Option.match(holder, { onNone: () => Effect.succeed(false), onSome: (current) => isAlive(current.owner) });
                        return yield* Ref.make(isHeld ? { isSet: false, version } : yield* lease(version));
                    }),
                    (writeRef) => Effect.flatMap(Ref.get(writeRef), ({ isSet, version }) => (isSet ? Effect.ignore(store.delete(key, { ifVersion: version })) : Effect.void)),
                );
                const { isSet } = yield* Ref.get(lastWrite);
                const renew = Ref.get(lastWrite).pipe(
                    Effect.flatMap(({ version }) => lease(version)),
                    Effect.tap((renewal) => Ref.set(lastWrite, renewal)),
                    Effect.uninterruptible,
                    Effect.tapError((error) => Effect.logWarning(`lock ${key} not renewed yet`, Cause.fail(error))),
                    Effect.retry(BACKOFF),
                    Effect.delay(Duration.divideUnsafe(Duration.fromInputUnsafe(ttl), 2)),
                    Effect.repeat({ while: (renewal) => renewal.isSet }),
                );
                yield* isSet ? Effect.forkScoped(renew) : Effect.void;
                return isSet;
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLease = Schema.decodeUnknownOption(Lease);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Store };
