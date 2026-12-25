import type { EngineInterface } from 'claude-code';
import { Clock, Duration, Effect, Option, Schedule, Schema, type Scope } from 'effect';
import { ModError } from '#/errors';
import { call } from '#/host/call';

// --- [VALUES] --------------------------------------------------------------------------

const CONFLICT_BACKOFF = Schedule.exponential(Duration.millis(10)).pipe(Schedule.jittered, Schedule.upTo({ times: 6 }));

// --- [TYPES] ---------------------------------------------------------------------------

const Lease = Schema.Struct({ owner: Schema.String, expiresAtMs: Schema.Finite });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLease = Schema.decodeUnknownOption(Lease);

function makeStore($: EngineInterface) {
    const read = (key: string) => call('store.get', key, () => $.store.get(key, { isVersioned: true }));
    const writeIf = (key: string, value: Schema.Json, ifVersion: number) => call('store.set', key, () => $.store.set(key, value, { ifVersion }));
    const codec = <A, I>(key: string, schema: Schema.Codec<A, I>) => {
        const json = Schema.toCodecJson(schema);
        const invalid = (error: Schema.SchemaError) => ModError.of({ _tag: 'InvalidReply', detail: error.message }, key, error);
        return { decode: (stored: unknown) => Option.fromUndefinedOr(stored).pipe(Option.map(Schema.decodeUnknownEffect(json)), Effect.transposeOption, Effect.mapError(invalid)), encode: (value: A) => Effect.mapError(Schema.encodeEffect(json)(value), invalid) };
    };
    return {
        get: <A, I>(key: string, schema: Schema.Codec<A, I>): Effect.Effect<Option.Option<A>, ModError> => Effect.flatMap(read(key), ({ value }) => codec(key, schema).decode(value)),
        set: <A, I>(key: string, schema: Schema.Codec<A, I>, value: NoInfer<A>): Effect.Effect<void, ModError> => Effect.flatMap(codec(key, schema).encode(value), (encoded) => call('store.set', key, () => $.store.set(key, encoded))),
        update: <A, I>(key: string, schema: Schema.Codec<A, I>, change: (current: Option.Option<A>) => Option.Option<A>, backoff: Schedule.Schedule<unknown, ModError> = CONFLICT_BACKOFF): Effect.Effect<Option.Option<A>, ModError> =>
            Effect.gen(function* () {
                const { decode, encode } = codec(key, schema);
                const { value, version } = yield* read(key);
                const changed = change(yield* decode(value));
                yield* Option.map(changed, (next) =>
                    Effect.flatMap(encode(next), (encoded) => writeIf(key, encoded, version)).pipe(
                        Effect.filterOrFail(
                            ({ isSet }) => isSet,
                            () => ModError.of({ _tag: 'Conflict', owner: key }, key),
                        ),
                    ),
                ).pipe(Effect.transposeOption);
                return changed;
            }).pipe(Effect.retry({ schedule: backoff, while: ({ reason }) => reason._tag === 'Conflict' })),
        lock: (key: string, { owner, ttl, isAlive = () => Effect.succeed(true) }: { readonly owner: string; readonly ttl: Duration.Input; readonly isAlive?: (owner: string) => Effect.Effect<boolean> }): Effect.Effect<boolean, ModError, Scope.Scope> =>
            Effect.acquireRelease(
                Effect.gen(function* () {
                    const [now, { value, version }] = yield* Effect.all([Clock.currentTimeMillis, read(key)]);
                    const holder = Option.filter(decodeLease(value), ({ expiresAtMs }) => expiresAtMs > now);
                    const isHeld = yield* Option.match(holder, { onNone: () => Effect.succeed(false), onSome: (lease) => isAlive(lease.owner) });
                    const written = isHeld ? { isSet: false, version } : yield* writeIf(key, { owner, expiresAtMs: now + Duration.toMillis(ttl) }, version);
                    return written.isSet ? Option.some(written.version) : Option.none();
                }),
                Option.match({ onNone: () => Effect.void, onSome: (ifVersion) => Effect.ignore(call('store.delete', key, () => $.store.delete(key, { ifVersion }))) }),
            ).pipe(Effect.map(Option.isSome)),
        remove: (key: string): Effect.Effect<void, ModError> => call('store.delete', key, () => $.store.delete(key)),
        keys: call('store.keys', $.plugin.name, () => $.store.keys()),
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeStore };
