import { Context, type Effect } from 'effect';
import type { Raster } from '#/content/raster';
import type { PdfError } from '#/errors';
import type { Recognition } from '#/ocr/recognition';

// --- [TYPES] ---------------------------------------------------------------------------

class Recognizer extends Context.Service<Recognizer, { readonly recognize: (raster: Raster, options: { readonly languages: readonly Intl.Locale[] }) => Effect.Effect<Recognition, PdfError> }>()('@rasm/pdf/ocr/recognizer') {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Recognizer };
