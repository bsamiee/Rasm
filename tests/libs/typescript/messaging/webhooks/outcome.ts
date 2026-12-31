import { Effect, Match, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Tagged = Schema.Struct({ _tag: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const outcome = <A, E, R>(effect: Effect.Effect<A, E, R>): Effect.Effect<string, never, R> => Effect.match(effect, { onSuccess: () => 'accepted', onFailure: nameOf });

const nameOf = Match.type<unknown>().pipe(
    Match.when(Schema.is(Schema.Struct({ reason: Tagged })), ({ reason }) => reason._tag),
    Match.when(Schema.is(Tagged), ({ _tag }) => _tag),
    Match.orElse(String),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { outcome };
