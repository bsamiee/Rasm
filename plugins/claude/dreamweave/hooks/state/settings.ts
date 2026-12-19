import { Engine } from '@rasm/claude-harness/session/engine';
import type { ModelEffort } from 'claude-code';
import { Config, ConfigProvider, Context, Effect, Option, Schema, Struct, SynchronizedRef } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const EffortOption = Schema.Literals(Struct.keys({ session: true, low: true, medium: true, high: true, xhigh: true, max: true } as const satisfies Record<'session' | ModelEffort, true>));

const initial = <S extends Schema.Constraint>(schema: S, value: NoInfer<S['Encoded']>) => Schema.withDecodingDefaultKey<S>(Effect.succeed(value))(schema);

class Values extends Schema.Opaque<Values>()(
    Schema.Struct({
        fork_enabled: initial(Schema.Boolean, true),
        fork_model: initial(Schema.NonEmptyString, 'session'),
        fork_effort: initial(EffortOption, 'session'),
        fork_writer_effort: initial(EffortOption, 'medium'),
        fork_sync_headless: initial(Schema.Boolean, false),
        dream_enabled: initial(Schema.Boolean, true),
        dream_interval_hours: initial(Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 720 })), 24),
        dream_min_sessions: initial(Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 100 })), 5),
        dream_model: initial(Schema.NonEmptyString, 'session'),
        dream_effort: initial(EffortOption, 'high'),
    }),
) {}

const decodeValues = Schema.decodeEffect(Values);

// --- [SERVICES] ------------------------------------------------------------------------

class Settings extends Context.Service<Settings>()('@rasm/dreamweave/hooks/state/settings', {
    make: Effect.gen(function* () {
        const [engine, provider] = yield* Effect.all([Engine, ConfigProvider.ConfigProvider]);
        const prefix = `${engine.plugin.name}.`;
        const applyEntry = (current: Values, { key, value }: { readonly key: string; readonly value: unknown }) =>
            Option.liftPredicate(key.slice(prefix.length), (field) => key.startsWith(prefix) && Object.hasOwn(Values.fields, field)).pipe(Option.match({ onNone: () => Effect.succeed(current), onSome: (field) => decodeValues({ ...current, [field]: value }) }));
        const load = Effect.gen(function* () {
            const [configured, rows] = yield* Effect.all([Config.schema(Values).parse(provider), engine.config.list]);
            return yield* Effect.reduce(rows, () => configured, applyEntry);
        });
        const held = yield* SynchronizedRef.make(yield* load);
        return { current: SynchronizedRef.get(held), refresh: SynchronizedRef.updateEffect(held, () => load), apply: (key: string, value: unknown) => SynchronizedRef.updateEffect(held, (current) => applyEntry(current, { key, value })) };
    }),
}) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Settings };
