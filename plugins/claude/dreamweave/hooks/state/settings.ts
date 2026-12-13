import { Engine } from '@rasm/claude-harness/session/engine';
import type { ModelEffort } from 'claude-code';
import { Config, ConfigProvider, Context, Effect, Layer, Option, Ref, Schema, Struct } from 'effect';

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

const decodeValues = Schema.decodeEffect(Values);

const applyEntry = (prefix: string, current: Values, entry: { readonly key: string; readonly value: unknown }) =>
    Option.liftPredicate(entry.key.slice(prefix.length), (field) => entry.key.startsWith(prefix) && field in Values.fields).pipe(Option.match({ onNone: () => Effect.succeed(current), onSome: (field) => decodeValues({ ...current, [field]: entry.value }) }));

// --- [SERVICES] ------------------------------------------------------------------------

class Settings extends Context.Service<Settings>()('@rasm/dreamweave/hooks/state/settings', {
    make: Effect.gen(function* () {
        const [engine, provider] = yield* Effect.all([Engine, ConfigProvider.ConfigProvider]);
        const prefix = `${engine.plugin.name}.`;
        const load = Effect.gen(function* () {
            const [configured, rows] = yield* Effect.all([Config.schema(Values).parse(provider), engine.config.list]);
            return yield* Effect.reduce(
                rows,
                () => configured,
                (held, row) => applyEntry(prefix, held, row),
            );
        });
        const held = yield* Ref.make(yield* load);
        return {
            current: Ref.get(held),
            refresh: load.pipe(Effect.tap((next) => Ref.set(held, next))),
            apply: (key: string, value: unknown) =>
                Ref.get(held).pipe(
                    Effect.flatMap((current) => applyEntry(prefix, current, { key, value })),
                    Effect.flatMap((next) => Ref.set(held, next)),
                ),
            resolveModel: (configured: string) => (configured === 'session' ? engine.model : Effect.succeed(configured)),
        };
    }),
}) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const settingsLayer = Layer.effect(Settings, Settings.make);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Settings, settingsLayer };
