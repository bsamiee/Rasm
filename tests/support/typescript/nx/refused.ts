import { Match, Predicate, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Aggregate = Schema.Struct({ errors: Schema.Array(Schema.Unknown) });
const Filed = Schema.Tuple([Schema.NullOr(Schema.String), Schema.Unknown]);
const Caused = Schema.Struct({ cause: Schema.Unknown });
const Stated = Schema.Struct({ message: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const raised = (value: unknown): readonly unknown[] =>
    Match.value(value).pipe(
        Match.when(Schema.is(Aggregate), ({ errors }) => errors.flatMap((entry) => raised(Schema.is(Filed)(entry) ? entry[1] : entry))),
        Match.when(Schema.is(Caused), (error) => [error, ...raised(error.cause)]),
        Match.when(Predicate.isObject, (error) => [error]),
        Match.orElse(() => []),
    );

const refused = (refusal: RegExp | Schema.Constraint) => (error: unknown) => raised(error).some(Predicate.isRegExp(refusal) ? (each) => Schema.is(Stated)(each) && refusal.test(each.message) : Schema.is(refusal));

// --- [EXPORTS] -------------------------------------------------------------------------

export { refused };
