import type { EngineInterface, StoreRead, StoreSetResult } from 'claude-code';
import { Boolean, Duration, Effect, Formatter, Match, Option, Predicate, Schedule, Schema, type Scope, Struct } from 'effect';
import { HarnessError } from '#/errors';
import { HostCall } from '#/host/call';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CAS_RETRY_SCHEDULE = Schedule.exponential(Duration.millis(10)).pipe(Schedule.jittered, Schedule.upTo({ times: 6 }));

// --- [MODELS] --------------------------------------------------------------------------

const Lease = Schema.Struct({
    owner: Schema.String,
    expiresAtMs: Schema.Finite,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeValue = <S extends Schema.Top & { readonly DecodingServices: never }>(key: string, schema: S, raw: unknown): Effect.Effect<S['Type'], HarnessError> =>
    Schema.decodeUnknownEffect(Schema.toCodecJson(schema))(raw).pipe(Effect.mapError((error) => HarnessError.of({ _tag: 'InvalidReply', detail: Formatter.format(error) }, key, error)));

const encodeValue = <S extends Schema.Top & { readonly EncodingServices: never }>(key: string, schema: S, value: S['Type']): Effect.Effect<Schema.Json, HarnessError> =>
    Schema.encodeEffect(Schema.toCodecJson(schema))(value).pipe(Effect.mapError((error) => HarnessError.of({ _tag: 'InvalidReply', detail: Formatter.format(error) }, key, error)));

// --- [COMPOSITION] ---------------------------------------------------------------------

function makeStore($: EngineInterface) {
    const getVersioned = (key: string): Effect.Effect<StoreRead, HarnessError> => HostCall.engine('store.get', key, () => $.store.get(key, { isVersioned: true }));
    const setIf = (key: string, value: Schema.Json, ifVersion: number): Effect.Effect<StoreSetResult, HarnessError> => HostCall.engine('store.set', key, () => $.store.set(key, value, { ifVersion }));
    return {
        get: <S extends Schema.Top & { readonly DecodingServices: never }>(key: string, schema: S): Effect.Effect<Option.Option<S['Type']>, HarnessError> =>
            HostCall.engine('store.get', key, () => $.store.get(key)).pipe(
                Effect.map(Option.fromUndefinedOr),
                Effect.flatMap((raw) => Option.map(raw, (value) => decodeValue(key, schema, value)).pipe(Effect.transposeOption)),
            ),
        set: <S extends Schema.Top & { readonly EncodingServices: never }>(key: string, schema: S, value: S['Type']): Effect.Effect<void, HarnessError> => encodeValue(key, schema, value).pipe(Effect.flatMap((encoded) => HostCall.engine('store.set', key, () => $.store.set(key, encoded)))),
        update: <S extends Schema.Top & { readonly DecodingServices: never; readonly EncodingServices: never }>(
            key: string,
            schema: S,
            change:
                | ((current: Option.Option<S['Type']>) => Option.Option<S['Type']>)
                | {
                      readonly compute: (current: Option.Option<S['Type']>) => Option.Option<S['Type']>;
                      readonly schedule?: Schedule.Schedule<unknown, HarnessError>;
                  },
        ): Effect.Effect<Option.Option<S['Type']>, HarnessError> => {
            const { compute, schedule } = Predicate.isFunction(change) ? { compute: change, schedule: CAS_RETRY_SCHEDULE } : { compute: change.compute, schedule: change.schedule ?? CAS_RETRY_SCHEDULE };
            return Effect.gen(function* () {
                const current = yield* getVersioned(key);
                const decoded = yield* Option.fromUndefinedOr(current.value).pipe(
                    Option.map((value) => decodeValue(key, schema, value)),
                    Effect.transposeOption,
                );
                return yield* Option.match(compute(decoded), {
                    onNone: () => Effect.succeedNone,
                    onSome: (next) =>
                        encodeValue(key, schema, next).pipe(
                            Effect.flatMap((encoded) => setIf(key, encoded, current.version)),
                            Effect.filterOrFail(Struct.get('isSet'), () => HarnessError.of({ _tag: 'Conflict', owner: key }, key)),
                            Effect.as(Option.some(next)),
                        ),
                });
            }).pipe(Effect.retry({ schedule, while: (error) => error.reason._tag === 'Conflict' }));
        },
        withLock: (key: string, options: { readonly owner: string; readonly ttl: Duration.Duration; readonly isAlive?: (owner: string) => Effect.Effect<boolean> }): Effect.Effect<boolean, HarnessError, Scope.Scope> =>
            Effect.acquireRelease(
                Effect.gen(function* () {
                    const now = yield* HostCall.engine('clock.now', 'clock', () => $.clock.now());
                    const lease = { owner: options.owner, expiresAtMs: now + Duration.toMillis(options.ttl) };
                    const claim = yield* setIf(key, lease, 0);
                    const reclaim = Effect.gen(function* () {
                        const current = yield* getVersioned(key);
                        const stale = yield* current.version === 0
                            ? Effect.succeed(true)
                            : Option.match(Schema.decodeUnknownOption(Lease)(current.value), {
                                  onNone: () => Effect.succeed(true),
                                  onSome: (held) =>
                                      Match.value({ expired: held.expiresAtMs <= now, check: options.isAlive }).pipe(
                                          Match.when({ expired: true }, () => Effect.succeed(true)),
                                          Match.when({ check: Match.defined }, ({ check }) => Effect.map(check(held.owner), Boolean.not)),
                                          Match.orElse(() => Effect.succeed(false)),
                                      ),
                              });
                        return yield* setIf(key, lease, current.version).pipe(
                            Effect.map(({ isSet, version }) => (isSet ? Option.some(version) : Option.none())),
                            Effect.when(Effect.succeed(stale)),
                            Effect.map(Option.flatten),
                        );
                    });
                    return claim.isSet ? Option.some(claim.version) : yield* reclaim;
                }),
                (acquired) =>
                    acquired.pipe(
                        Option.map((ifVersion) => Effect.ignore(HostCall.engine('store.delete', key, () => $.store.delete(key, { ifVersion })))),
                        Effect.transposeOption,
                        Effect.asVoid,
                    ),
            ).pipe(Effect.map(Option.isSome)),
        remove: (key: string): Effect.Effect<void, HarnessError> => HostCall.engine('store.delete', key, () => $.store.delete(key)),
        keys: HostCall.engine<readonly string[]>('store.keys', $.plugin.name, () => $.store.keys()),
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeStore };
