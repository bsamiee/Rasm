import { Effect, Predicate, Schema, SchemaGetter, SchemaIssue } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Matcher = Schema.declare((input: unknown): input is Predicate.Predicate<string> => Predicate.isFunction(input), { expected: 'string predicate' });

const Patterns = Schema.ArrayEnsure(Schema.Union([Schema.String, Schema.RegExp])).pipe(
    Schema.decodeTo(Matcher, {
        decode: SchemaGetter.transformEffect((patterns: readonly (string | RegExp)[], options) =>
            Effect.try({
                try: () => {
                    const compiled = patterns.map((pattern) => {
                        const literal = typeof pattern === 'string' ? /^\/(?<body>.*)\/(?<flags>[a-z]*)$/v.exec(pattern)?.groups : undefined;
                        return literal === undefined ? pattern : new RegExp(literal['body'] ?? '', literal['flags']);
                    });
                    return (text: string) => compiled.some((pattern) => (typeof pattern === 'string' ? text === pattern : text.search(pattern) !== -1));
                },
                catch: () => new SchemaIssue.InvalidValue({ expected: 'literal strings or valid /pattern/flags regular expressions' }, patterns, options),
            }),
        ),
        encode: SchemaGetter.forbidden(() => 'compiled patterns keep no source'),
    }),
    Schema.withDecodingDefaultKey(Effect.succeed([])),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Patterns };
