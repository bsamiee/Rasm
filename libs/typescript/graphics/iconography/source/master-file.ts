import { Option, Schema, SchemaTransformation } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Size = Schema.Int.check(Schema.isGreaterThan(0));
const isSized = Schema.is(Schema.TemplateLiteral([Schema.String, '-', Size]));

class MasterFile extends Schema.Class<MasterFile, { readonly brand: unique symbol }>('MasterFile')(Schema.Struct({ stem: Schema.NonEmptyString, size: Schema.Option(Size) }).check(Schema.makeFilter(({ stem, size }) => Option.isSome(size) || !isSized(stem), { expected: 'a size beside a stem that ends in one' }))) {
    static readonly Name = Schema.Union([Schema.TemplateLiteralParser([Schema.NonEmptyString, '-', Size, '.svg']), Schema.TemplateLiteralParser([Schema.NonEmptyString, '.svg'])]).pipe(
        Schema.decodeTo(
            MasterFile,
            SchemaTransformation.transform({
                decode: (parts) => (parts.length === 4 ? { stem: parts[0], size: Option.some(parts[2]) } : { stem: parts[0], size: Option.none() }),
                encode: ({ stem, size }) => Option.match(size, { onNone: () => [stem, '.svg'] as const, onSome: (px) => [stem, '-', px, '.svg'] as const }),
            }),
        ),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { MasterFile };
