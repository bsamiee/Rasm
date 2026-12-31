import { Array, Effect, flow, Record, Schema, SchemaGetter, SchemaIssue, SchemaTransformation, String, Struct } from 'effect';
import { parseDictionary, serializeDictionary, Token } from 'structured-headers';
import { DeltaSeconds } from '#/message/delta-seconds';

// --- [TYPES] ---------------------------------------------------------------------------

const Argument = Schema.Union([Schema.Finite, Schema.String, Schema.Boolean]);
const Flag = Schema.optionalKey(Schema.Literal(true));
const Seconds = Schema.optionalKey(DeltaSeconds);

const Qualified = Schema.Union([Schema.Literal(true), Schema.String.pipe(Schema.decodeTo(Schema.NonEmptyArray(Schema.String.check(Schema.isPattern(/^[\w!#$%&'*+\-.^`\|~]+$/v))), SchemaTransformation.transform({ decode: flow(String.split(','), Array.map(String.trim)), encode: (names) => names.join(', ') })))]).pipe(
    Schema.optionalKey,
);

class CacheControl extends Schema.Class<CacheControl, { readonly brand: unique symbol }>('CacheControl')({
    public: Flag,
    private: Qualified,
    ...Struct.Record(['max-age', 's-maxage', 'stale-while-revalidate', 'stale-if-error'], Seconds),
    'no-cache': Qualified,
    ...Struct.Record(['no-store', 'no-transform', 'must-revalidate', 'proxy-revalidate', 'must-understand', 'immutable'], Flag),
    'max-stale': Schema.optionalKey(Schema.Union([Schema.Literal(true), DeltaSeconds])),
    'min-fresh': Seconds,
    'only-if-cached': Flag,
}) {
    static readonly FromString: Schema.Codec<CacheControl, string> = Schema.String.pipe(
        Schema.decodeTo(Schema.Record(Schema.String, Argument), {
            decode: SchemaGetter.transformEffect((header, options) =>
                Effect.try({
                    try: () =>
                        Record.filter(
                            Record.fromIterableWith(parseDictionary(String.toLowerCase(header)), ([directive, [value]]) => [directive, value instanceof Token ? value.toString() : value]),
                            isArgument,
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const isArgument = Schema.is(Argument);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CacheControl };
