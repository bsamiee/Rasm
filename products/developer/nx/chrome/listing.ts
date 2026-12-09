import { NxError } from '@rasm/nx/errors';
import { Effect, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Listing extends Schema.Class<Listing, { readonly brand: unique symbol }>('Listing')({
    item: Schema.optionalKey(Schema.String),
    category: Schema.String,
    description: Schema.String,
    purpose: Schema.String,
    justifications: Schema.Record(Schema.String, Schema.String),
    data: Schema.Array(Schema.Literals(['Personally identifiable information', 'Health information', 'Financial and payment information', 'Authentication information', 'Personal communications', 'Location', 'Web history', 'User activity', 'Website content'])),
}) {
    static readonly file = 'store.json';
    static readonly #decode = Schema.decodeEffect(Schema.fromJsonString(Listing), { onExcessProperty: 'error' });
    static readonly decode = (text: string, file: string) => Listing.#decode(text).pipe(Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [file] }, file)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Listing };
