import { Effect, Predicate, Schema, SchemaGetter, SchemaIssue } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const matcher = (pattern: string | RegExp): Predicate.Predicate<string> => {
    const literal = Predicate.isString(pattern) ? /^\/(?<body>.*)\/(?<flags>[a-z]*)$/v.exec(pattern)?.groups : undefined;
    const expression = literal === undefined ? pattern : new RegExp(literal['body'] ?? '', literal['flags']);
    return Predicate.isString(expression) ? (text) => text === expression : (text) => text.search(expression) !== -1;
};

// --- [TYPES] ---------------------------------------------------------------------------

const Patterns = Schema.ArrayEnsure(Schema.Union([Schema.String, Schema.RegExp])).pipe(
    Schema.decodeTo(
        Schema.declare((input: unknown): input is Predicate.Predicate<string> => Predicate.isFunction(input), { expected: 'string predicate' }),
        {
            decode: SchemaGetter.transformEffect((patterns: readonly (string | RegExp)[], options) => Effect.try({ try: () => Predicate.some(patterns.map(matcher)), catch: () => new SchemaIssue.InvalidValue({ expected: 'literal strings or valid /pattern/flags regular expressions' }, patterns, options) })),
            encode: SchemaGetter.forbidden(() => 'compiled patterns keep no source'),
        },
    ),
    Schema.withDecodingDefaultKey(Effect.succeed([])),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Patterns };
