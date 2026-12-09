import { Context, type Effect, Schema, Tuple } from 'effect';
import type { Raster } from '#/content/raster';
import type { PdfError } from '#/errors';
import type { Recognition } from '#/ocr/recognition';

// --- [SERVICES] ------------------------------------------------------------------------

class Recognizer extends Context.Service<Recognizer, { readonly recognize: (bitmap: typeof Raster.Bitmap.Type, options: { readonly languages: readonly Intl.Locale[] }) => Effect.Effect<Recognition, PdfError> }>()('@rasm/pdf/ocr/recognizer') {
    static readonly VisionOptions = Schema.Union([Schema.Struct({ request: Schema.Literal('Text'), level: Schema.optionalKey(Schema.Literals(['Accurate', 'Fast'])) }), Schema.Struct({ request: Schema.Literal('Documents') })]).mapMembers(
        Tuple.map(Schema.fieldsAssign({ words: Schema.String.pipe(Schema.Array, Schema.optionalKey) })),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Recognizer };
