import { Effect, Schema } from 'effect';
import { Prompt, Tool, Toolkit } from 'effect/ai';

// --- [COMPOSITION] ---------------------------------------------------------------------

const toolkit = Toolkit.make(Tool.make('swatch', { description: 'Shows what an address holds, once as each media type', parameters: Schema.Struct({ address: Schema.String, mediaTypes: Schema.Array(Schema.String) }), success: Schema.String }));
const swatches = { toolkit, layer: toolkit.toLayer({ swatch: ({ address, mediaTypes }, { modelOutput }) => Effect.as(modelOutput(mediaTypes.map((mediaType) => Prompt.filePart({ mediaType, data: new URL(address) }))), 'shown') }) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { swatches };
