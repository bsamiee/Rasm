import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Message = Schema.TaggedUnion({ Page: { number: Schema.Int }, Thumbnail: { image: Schema.instanceOf(Blob) }, Done: {} });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Message };
