import { Transform } from '@rasm/vector/primitives/transform';
import { Array, Effect, Option, Schema } from 'effect';
import { MIMEType } from 'whatwg-mimetype';
import { Document } from '#/document';
import { PdfError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const Extent = Schema.Struct({ width: Positive, height: Positive });
const Refusal = Schema.Struct({ message: Schema.String.check(Schema.isStartingWith('cannot find document handler')) });

class Source extends Schema.Opaque<Source>()(Schema.Struct({ bytes: Schema.Uint8Array, media: Schema.instanceOf(MIMEType) })) {}

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        layout: Schema.optionalKey(Schema.Struct({ size: Extent, em: Positive })),
        style: Schema.optionalKey(Schema.Struct({ publisher: Schema.Boolean, css: Schema.optionalKey(Schema.String) })),
        page: Schema.optionalKey(Schema.Struct({ size: Extent, alignment: Schema.optionalKey(Transform.Alignment) })),
    }),
) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const decodeOptions = Schema.decodeEffect(Options);
const isRefusal = Schema.is(Refusal);

const Formats = {
    Source,
    Options,
    document: Effect.fn('Formats.document')(function* (sources: Array.NonEmptyReadonlyArray<Source>, options: Options = {}) {
        const { layout, style, page } = yield* decodeOptions(options);
        const mupdf = yield* Document.mupdf;
        const output = yield* Document.acquire(() => new mupdf.Buffer(), 'conversion output');
        const writer = yield* Document.acquire(() => new mupdf.DocumentWriter(output, 'pdf', ''), 'conversion writer');
        yield* Effect.forEach(
            sources,
            Effect.fnUntraced(function* ({ bytes, media: { essence } }) {
                const source = yield* Effect.acquireRelease(Effect.try({ try: () => mupdf.Document.openDocument(bytes, essence), catch: (cause) => PdfError.of(isRefusal(cause) ? { _tag: 'Unsupported', engine: 'mupdf' } : { _tag: 'Malformed' }, essence, cause) }), (opened) => Effect.sync(() => opened.destroy()));
                yield* Effect.when(
                    PdfError.of({ _tag: 'PasswordRequired' }, essence),
                    Effect.sync(() => source.needsPassword()),
                );
                yield* Option.fromUndefinedOr(style).pipe(
                    Option.map(({ publisher, css }) => Effect.try({ try: () => source.style(publisher, css ?? ''), catch: PdfError.from({ _tag: 'Engine', engine: 'mupdf' }, `${essence} style`) })),
                    Effect.transposeOption,
                );
                yield* Option.fromUndefinedOr(layout).pipe(
                    Option.map(({ size, em }) => Effect.try({ try: () => source.layout(size.width, size.height, em), catch: PdfError.from({ _tag: 'Engine', engine: 'mupdf' }, `${essence} layout`) })),
                    Effect.transposeOption,
                );
                const pages = yield* Effect.try({ try: () => source.countPages(), catch: PdfError.from({ _tag: 'Malformed' }, essence) });
                yield* Effect.forEach(
                    Array.allocate(pages).keys(),
                    Effect.fnUntraced(function* (index) {
                        const subject = `${essence} page ${index + 1}`;
                        const loaded = yield* Document.acquire(() => source.loadPage(index), subject, { _tag: 'Malformed' });
                        const bounds = Document.box.get(loaded.getBounds());
                        const size = page?.size ?? bounds.size;
                        const { a, b, c, d, e, f } = yield* Effect.fromOption(Transform.viewport(bounds, size, page?.alignment), () => PdfError.of({ _tag: 'Malformed' }, subject));
                        const device = yield* Document.acquire(() => writer.beginPage([0, 0, size.width, size.height]), subject);
                        yield* Effect.try({
                            try: () => {
                                loaded.run(device, [a, b, c, d, e, f]);
                                writer.endPage();
                            },
                            catch: PdfError.from({ _tag: 'Engine', engine: 'mupdf' }, subject),
                        });
                    }, Effect.scoped),
                    { discard: true },
                );
            }, Effect.scoped),
            { discard: true },
        );
        yield* Effect.try({ try: () => writer.close(), catch: PdfError.from({ _tag: 'Engine', engine: 'mupdf' }, 'conversion writer') });
        return output.asUint8Array().slice();
    }, Effect.scoped),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Formats };
