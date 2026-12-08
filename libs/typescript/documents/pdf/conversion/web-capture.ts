import { Context, type Effect, Schema } from 'effect';
import type { Page } from 'playwright-core';
import type { Standard } from '#/conformance/standard';
import type { PdfError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const Source = Schema.TaggedUnion({
    Url: { url: Schema.URL },
    Html: { html: Schema.String, base: Schema.Option(Schema.URL) },
    Svg: { svg: Schema.String },
});

// --- [SERVICES] ------------------------------------------------------------------------

class WebCapture extends Context.Service<WebCapture, { readonly print: (source: typeof Source.Type, options?: Omit<NonNullable<Parameters<Page['pdf']>[0]>, 'path' | 'tagged' | 'outline'> & { readonly standard?: Extract<typeof Standard.Type, 'ua1'> }) => Effect.Effect<Uint8Array, PdfError> }>()(
    '@rasm/pdf/conversion/web-capture/WebCapture',
) {
    static readonly Source = Source;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebCapture };
