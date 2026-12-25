import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Severity = Schema.Literals(['Info', 'Warn', 'Error']);

class Finding extends Schema.Class<Finding, { readonly brand: unique symbol }>('Finding')({
    code: Schema.NonEmptyString,
    detail: Schema.String,
    severity: Severity,
    pages: Schema.Array(Schema.Natural),
    fixed: Schema.Boolean,
    clause: Schema.Option(Schema.NonEmptyString),
    source: Schema.Literals(['kura', 'page-validation', 'pdfnative']),
}) {
    static readonly Severity = Severity;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Finding };
