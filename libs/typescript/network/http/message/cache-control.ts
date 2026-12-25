import { Array, Duration, Effect, flow, Record, Schema, SchemaIssue, SchemaTransformation, String } from 'effect';
import { parseDictionary, serializeDictionary, Token } from 'structured-headers';

// --- [TYPES] ---------------------------------------------------------------------------

const Seconds = Schema.Union([Schema.Natural, Schema.String.check(Schema.isPattern(/^\d+$/v)).pipe(Schema.decodeTo(Schema.Natural, SchemaTransformation.numberFromString))]).pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.transform({ decode: Duration.seconds, encode: flow(Duration.toSeconds, Math.floor) })));
const Delta = Schema.optionalKey(Seconds);
const Flag = Schema.Literal(true).pipe(Schema.optionalKey);
const Argument = Schema.Union([Schema.Finite, Schema.String, Schema.Boolean]);
const Qualified = Schema.Union([Schema.Literal(true), Schema.String.pipe(Schema.decodeTo(Schema.NonEmptyArray(Schema.String.check(Schema.isPattern(/^[\w!#$%&'*+\-.^`\|~]+$/v))), SchemaTransformation.transform({ decode: flow(String.split(','), Array.map(String.trim)), encode: (names) => names.join(', ') })))]).pipe(
    Schema.optionalKey,
);

class CacheControl extends Schema.Opaque<CacheControl>()(
    Schema.String.pipe(
        Schema.decodeTo(
            Schema.Record(Schema.String, Argument),
            SchemaTransformation.transformEffect({
                decode: (header, options) =>
                    Effect.try({
                        try: () =>
                            Record.filter(
                                Record.fromIterableWith(parseDictionary(String.toLowerCase(header)), ([directive, [value]]) => [directive, value instanceof Token ? value.toString() : value]),
                                Schema.is(Argument),
                            ),
                        catch: () => new SchemaIssue.InvalidValue({ message: 'RFC 9111 Cache-Control field value' }, header, options),
                    }),
                encode: (directives, options) => Effect.try({ try: () => serializeDictionary(directives), catch: () => new SchemaIssue.InvalidValue({ message: 'directives RFC 8941 serializes' }, directives, options) }),
            }),
        ),
        Schema.decodeTo(
            Schema.Struct({
                public: Flag,
                private: Qualified,
                'max-age': Delta,
                's-maxage': Delta,
                'stale-while-revalidate': Delta,
                'stale-if-error': Delta,
                'no-cache': Qualified,
                'no-store': Flag,
                'no-transform': Flag,
                'must-revalidate': Flag,
                'proxy-revalidate': Flag,
                'must-understand': Flag,
                immutable: Flag,
                'max-stale': Schema.optionalKey(Schema.Union([Schema.Literal(true), Seconds])),
                'min-fresh': Delta,
                'only-if-cached': Flag,
            }),
        ),
    ),
) {
    static readonly noStore: CacheControl = { private: true, 'no-store': true };

    static readonly isShared = (directives: CacheControl) => directives['no-store'] !== true && directives.private !== true;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CacheControl };
