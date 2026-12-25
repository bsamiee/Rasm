import { Effect, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Effort = Schema.Literals(['session', 'low', 'medium', 'high', 'xhigh', 'max']);

const initial = <S extends Schema.Constraint>(schema: S, value: NoInfer<S['Encoded']>) => Schema.withDecodingDefaultKey<S>(Effect.succeed(value))(schema);

class Settings extends Schema.Opaque<Settings>()(
    Schema.Struct({
        capture_enabled: initial(Schema.Boolean, true),
        capture_model: initial(Schema.NonEmptyString, 'session'),
        capture_judge_effort: initial(Effort, 'session'),
        capture_writer_effort: initial(Effort, 'medium'),
        capture_headless: initial(Schema.Boolean, false),
        dream_enabled: initial(Schema.Boolean, true),
        dream_interval_hours: initial(Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 720 })), 24),
        dream_min_sessions: initial(Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 100 })), 5),
        dream_model: initial(Schema.NonEmptyString, 'session'),
        dream_effort: initial(Effort, 'high'),
    }),
) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Settings };
