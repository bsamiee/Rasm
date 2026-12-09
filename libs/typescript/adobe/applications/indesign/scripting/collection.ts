import { Schema, SchemaTransformation, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Collection extends Schema.Opaque<Collection>()(Schema.Struct({ type: Schema.String, specifier: Schema.OptionFromOptionalKey(Schema.String), length: Schema.Int })) {
    static readonly Count = Schema.Struct({ length: Schema.Int }).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.transform({ decode: Struct.get('length'), encode: (length) => ({ length }) })));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Collection };
