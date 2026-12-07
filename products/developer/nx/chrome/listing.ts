import { Effect, Schema } from 'effect';
import { ChromeError } from '#/errors';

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
    static readonly decode = (text: string, file: string) => Listing.#decode(text).pipe(Effect.mapError(ChromeError.of({ _tag: 'Undecodable' }, file)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Listing };
