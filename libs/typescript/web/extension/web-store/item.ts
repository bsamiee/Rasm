import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class WebStoreItem extends Schema.Class<WebStoreItem, { readonly brand: unique symbol }>('WebStoreItem')({
    itemId: Schema.optionalKey(Schema.String),
    category: Schema.String,
    description: Schema.String,
    purpose: Schema.String,
    justifications: Schema.Record(Schema.String, Schema.String),
    dataUsage: Schema.Array(Schema.Literals(['Personally identifiable information', 'Health information', 'Financial and payment information', 'Authentication information', 'Personal communications', 'Location', 'Web history', 'User activity', 'Website content'])),
}) {
    static readonly file = 'store.json';
    static readonly Json = Schema.fromJsonString(WebStoreItem);
    static readonly decodeOptions = { options: { onExcessProperty: 'error' } } as const;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebStoreItem };
