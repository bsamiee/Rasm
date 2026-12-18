import { Predicate, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const isAggregate = Schema.is(Schema.Struct({ errors: Schema.Array(Schema.Unknown) }));
const isFiled = Schema.is(Schema.Tuple([Schema.NullOr(Schema.String), Schema.Unknown]));
const isCaused = Schema.is(Schema.Struct({ cause: Schema.Unknown }));
const isStated = Schema.is(Schema.Struct({ message: Schema.String }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const matchError = (pattern: RegExp | Schema.Constraint) => {
    const matches = Predicate.isRegExp(pattern) ? (error: unknown) => isStated(error) && error.message.search(pattern) !== -1 : Schema.is(pattern);
    return (error: unknown): boolean => {
        const seen = new WeakSet<object>();
        const visit = (value: unknown): boolean => {
            const marked = Predicate.isObject(value) && !seen.has(value) ? seen.add(value) : undefined;
            return marked !== undefined && (isAggregate(value) ? value.errors.some((entry) => visit(isFiled(entry) ? entry[1] : entry)) : matches(value) || (isCaused(value) && visit(value.cause)));
        };
        return visit(error);
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { matchError };
