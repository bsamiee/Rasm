import { Predicate, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAggregate = Schema.is(Schema.Struct({ errors: Schema.Array(Schema.Unknown) }));
const isFiled = Schema.is(Schema.Tuple([Schema.NullOr(Schema.String), Schema.Unknown]));
const isCaused = Schema.is(Schema.Struct({ cause: Schema.Unknown }));
const isStated = Schema.is(Schema.Struct({ message: Schema.String }));

const causes = (error: unknown): readonly object[] => {
    const visited = new WeakSet<object>();
    const visit = (value: object): readonly object[] => {
        visited.add(value);
        const own = isAggregate(value) ? [] : [value];
        const inner = isAggregate(value) ? value.errors.map((entry) => (isFiled(entry) ? entry[1] : entry)) : [isCaused(value) ? value.cause : undefined];
        return [...own, ...inner.filter(Predicate.isObject).flatMap((next) => (visited.has(next) ? [] : visit(next)))];
    };
    return Predicate.isObject(error) ? visit(error) : [];
};

const matchError = Object.assign(
    (pattern: RegExp | Schema.Constraint) => {
        const matches = Predicate.isRegExp(pattern) ? (error: unknown) => isStated(error) && error.message.search(pattern) !== -1 : Schema.is(pattern);
        return (error: unknown): boolean => causes(error).some(matches);
    },
    { causes },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { matchError };
