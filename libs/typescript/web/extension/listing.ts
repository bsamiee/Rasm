import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class Listing extends Schema.Class<Listing, { readonly brand: unique symbol }>('Listing')({
    item: Schema.optionalKey(Schema.String),
    category: Schema.String,
    description: Schema.String,
    purpose: Schema.String,
    justifications: Schema.Record(Schema.String, Schema.String),
    data: Schema.Array(Schema.Literals(['Personally identifiable information', 'Health information', 'Financial and payment information', 'Authentication information', 'Personal communications', 'Location', 'Web history', 'User activity', 'Website content'])),
}) {
    static readonly file = 'store.json';
    static readonly Json = Schema.fromJsonString(Listing);
    static readonly decoding = { options: { onExcessProperty: 'error' } } as const;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Listing };
