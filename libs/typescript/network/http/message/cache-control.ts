import { Array, Duration, Effect, flow, Record, Schema, SchemaGetter, SchemaIssue, SchemaTransformation, String } from 'effect';
import { parseDictionary, serializeDictionary, Token } from 'structured-headers';
import { isLifetime } from '#/lifetime';

// --- [TYPES] ---------------------------------------------------------------------------

const Seconds = Schema.Union([Schema.Natural, Schema.String.check(Schema.isPattern(/^\d+$/v)).pipe(Schema.decodeTo(Schema.Natural, SchemaTransformation.numberFromString))]).pipe(
    Schema.decodeTo(Schema.Duration.check(isLifetime), SchemaTransformation.transform({ decode: Duration.seconds, encode: flow(Duration.toSeconds, Math.floor) })),
);
const Lifetime = Schema.optionalKey(Seconds);
const Flag = Schema.Literal(true).pipe(Schema.optionalKey);
const Argument = Schema.Union([Schema.Finite, Schema.String, Schema.Boolean]);
const Qualified = Schema.Union([Schema.Literal(true), Schema.String.pipe(Schema.decodeTo(Schema.NonEmptyArray(Schema.String.check(Schema.isPattern(/^[\w!#$%&'*+\-.^`\|~]+$/v))), SchemaTransformation.transform({ decode: flow(String.split(','), Array.map(String.trim)), encode: (names) => names.join(', ') })))]).pipe(
    Schema.optionalKey,
);

class CacheControl extends Schema.Class<CacheControl, { readonly brand: unique symbol }>('CacheControl')({
    public: Flag,
    private: Qualified,
    'max-age': Lifetime,
    's-maxage': Lifetime,
    'stale-while-revalidate': Lifetime,
    'stale-if-error': Lifetime,
    'no-cache': Qualified,
    'no-store': Flag,
    'no-transform': Flag,
    'must-revalidate': Flag,
    'proxy-revalidate': Flag,
    'must-understand': Flag,
    immutable: Flag,
    'max-stale': Schema.optionalKey(Schema.Union([Schema.Literal(true), Seconds])),
    'min-fresh': Lifetime,
    'only-if-cached': Flag,
}) {
    static readonly FromString: Schema.Codec<CacheControl, string> = Schema.String.pipe(
        Schema.decodeTo(Schema.Record(Schema.String, Argument), {
            decode: SchemaGetter.transformEffect((header, options) =>
                Effect.try({
                    try: () =>
                        Record.filter(
                            Record.fromIterableWith(parseDictionary(String.toLowerCase(header)), ([directive, [value]]) => [directive, value instanceof Token ? value.toString() : value]),
                            Schema.is(Argument),
                        ),
                    catch: () => new SchemaIssue.InvalidValue({ message: 'RFC 9111 Cache-Control field value' }, header, options),
                }),
            ),
            encode: SchemaGetter.transform(serializeDictionary),
        }),
        Schema.decodeTo(CacheControl),
    );

    static readonly noStore = CacheControl.make({ private: true, 'no-store': true });

    static readonly #format = Schema.encodeSync(CacheControl.FromString);

    get header(): string {
        return CacheControl.#format(this);
    }

    get isShared(): boolean {
        return this['no-store'] !== true && this.private !== true;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CacheControl };
