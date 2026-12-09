import { Engine } from '@rasm/claude-harness/session/engine';
import type { ModelEffort } from 'claude-code';
import { Array, Config, ConfigProvider, Context, Effect, Layer, Option, Ref, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const EffortOption = Schema.Literals(
    Struct.keys({
        session: true,
        low: true,
        medium: true,
        high: true,
        xhigh: true,
        max: true,
    } as const satisfies Record<'session' | ModelEffort, true>),
);

class Values extends Schema.Opaque<Values>()(
    Schema.Struct({
        fork_enabled: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))),
        fork_model: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('session'))),
        fork_effort: EffortOption.pipe(Schema.withDecodingDefaultKey(Effect.succeed('session' as const))),
        fork_writer_effort: EffortOption.pipe(Schema.withDecodingDefaultKey(Effect.succeed('medium' as const))),
        fork_sync_headless: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        dream_enabled: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))),
        dream_interval_hours: Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 720 })).pipe(Schema.withDecodingDefaultKey(Effect.succeed(24))),
        dream_min_sessions: Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 100 })).pipe(Schema.withDecodingDefaultKey(Effect.succeed(5))),
        dream_model: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('session'))),
        dream_effort: EffortOption.pipe(Schema.withDecodingDefaultKey(Effect.succeed('high' as const))),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const applyEntry = (prefix: string, current: Values, entry: { readonly key: string; readonly value: unknown }) =>
    Option.fromNullishOr(entry.key.startsWith(prefix) ? entry.key.slice(prefix.length) : undefined).pipe(
        Option.filter((field) => field in Values.fields),
        Option.flatMap((field) => Schema.decodeOption(Values)({ ...current, [field]: entry.value })),
        Option.getOrElse(() => current),
    );

// --- [SERVICES] ------------------------------------------------------------------------

class Settings extends Context.Service<Settings>()('@rasm/dreamweave/hooks/state/settings', {
    make: Effect.gen(function* () {
        const [engine, provider] = yield* Effect.all([Engine, ConfigProvider.ConfigProvider]);
        const prefix = `${engine.plugin.name}.`;
        const load = Effect.gen(function* () {
            const fallback = yield* Config.schema(Values)
                .parse(provider)
                .pipe(
                    Effect.catch(() => Schema.decodeEffect(Values)({})),
                    Effect.orDie,
                );
            const rows = yield* engine.config.list.pipe(Effect.orElseSucceed(Array.empty));
            return rows.reduce((acc, row) => applyEntry(prefix, acc, row), fallback);
        });
        const held = yield* Ref.make(yield* load);
        return {
            current: Ref.get(held),
            refresh: load.pipe(Effect.tap((next) => Ref.set(held, next))),
            apply: (key: string, value: unknown) => Ref.update(held, (current) => applyEntry(prefix, current, { key, value })),
            resolveModel: (configured: string) => (configured === 'session' ? engine.model : Effect.succeed(configured)),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Settings };
