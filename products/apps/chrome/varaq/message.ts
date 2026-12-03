import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Message = Schema.TaggedUnion({
    Released: { key: Schema.String },
    Ready: { key: Schema.String },
    Opened: { key: Schema.String, host: Schema.Int, by: Schema.Int, held: Schema.Boolean },
    Step: { by: Schema.Int },
    Show: { key: Schema.String, zoom: Schema.Finite, seed: Schema.String, count: Schema.Int },
    Thumbnails: { key: Schema.String, images: Schema.ReadonlyMap(Schema.String, Schema.instanceOf(Blob)) },
    Close: { key: Schema.String },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Message };
