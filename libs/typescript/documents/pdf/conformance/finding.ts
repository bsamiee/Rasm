import { Effect, Number, Schema, SchemaTransformation } from 'effect';
import { PdfError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const Severity = Schema.Literals(['Info', 'Warn', 'Error']);

class Finding extends Schema.Class<Finding, { readonly brand: unique symbol }>('Finding')({
    code: Schema.NonEmptyString,
    detail: Schema.String,
    severity: Schema.Literals([1, 2, 3]).transform(Severity.literals),
    pages: Schema.Array(Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)).pipe(Schema.decodeTo(Schema.Natural, SchemaTransformation.transform({ decode: Number.decrement, encode: Number.increment })))),
    fixed: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
    clause: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    guidance: Schema.OptionFromOptionalKey(Schema.Struct({ possibleCause: Schema.String, suggestedFix: Schema.String })),
    source: PdfError.Engine.pick(['kura', 'page-validation']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('kura'))),
}) {
    static readonly Severity = Severity;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Finding };
