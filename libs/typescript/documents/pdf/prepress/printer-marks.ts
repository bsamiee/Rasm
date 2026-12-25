import { Box } from '@rasm/vector/primitives/box';
import { Transform } from '@rasm/vector/primitives/transform';
import { Data, Effect, Option, type Record, Result, Stream } from 'effect';
import type { PageBox } from 'mupdf';
import { buildPrinterMarksOps, type PrinterMarksOptions, type PrintOptions, resolvePrintBoxes, validatePrintOptions } from 'pdfnative';
import type { PdfDocument } from '#/document';
import { PdfError } from '#/errors';
import { PdfObject } from '#/object';
import type { Page } from '#/page';

// --- [VALUES] --------------------------------------------------------------------------

const REGISTRATION = ['Separation', 'All', 'DeviceCMYK', { FunctionType: 2, Domain: [0, 1], C0: [0, 0, 0, 0], C1: [1, 1, 1, 1], N: 1 }] as const;

// --- [TYPES] ---------------------------------------------------------------------------

class PrinterMarks extends Data.Class<PrinterMarksOptions & { readonly bleed?: number }> {
    static readonly boundaries = (media: Box, print: PrintOptions, tagged?: Parameters<typeof validatePrintOptions>[3]): Result.Result<Record<PageBox, Box>, PdfError> =>
        Result.try({
            try: () => {
                validatePrintOptions(print, media.width, media.height, tagged);
                const { trim } = resolvePrintBoxes(print, media.width, media.height);
                const toBox = (corners: readonly [number, number, number, number] | null | undefined, otherwise: Box) => Option.match(Option.fromNullishOr(corners), { onNone: () => otherwise, onSome: (tuple) => Box.fromTuple(tuple).transform(Transform.translate(media)) });
                const crop = toBox(print.cropBox, media);
                return { MediaBox: media, CropBox: crop, BleedBox: toBox(print.bleedBox, print.bleed === undefined ? crop : media), TrimBox: toBox(trim, crop), ArtBox: toBox(print.artBox, crop) };
            },
            catch: PdfError.from({ _tag: 'Invalid' }, 'print boxes'),
        });

    add(document: PdfDocument, pages?: readonly number[]): Effect.Effect<void, PdfError> {
        return Effect.flatMap(
            document.use('output intents', (pdf) => {
                const components = PdfObject.elements(pdf.getTrailer().get('Root', 'OutputIntents')).map((intent) => intent.get('DestOutputProfile', 'N'));
                const subtractive = components.filter((count) => count.isNumber()).every((count) => count.asNumber() === REGISTRATION[3].C1.length);
                return { isTagged: pdf.getTrailer().get('Root', 'MarkInfo', 'Marked').asBoolean(), registration: subtractive ? [pdf.addObject(REGISTRATION)] : [] };
            }),
            ({ isTagged, registration }) =>
                document
                    .pages(
                        Effect.fnUntraced({ self: this }, function* (this: PrinterMarks, page: Page) {
                            const { MediaBox: media } = page.boundaries;
                            yield* page.declaredBoundaries.has('TrimBox')
                                ? Effect.void
                                : Effect.fromOption(Option.fromUndefinedOr(this.bleed), () => PdfError.of({ _tag: 'Missing' }, `page ${page.index + 1} TrimBox`)).pipe(
                                      Effect.flatMap((inset) => Effect.fromResult(PrinterMarks.boundaries(media, { bleed: inset }))),
                                      Effect.flatMap(({ TrimBox, BleedBox }) => page.setBoundaries({ TrimBox, BleedBox })),
                                  );
                            const { user } = page;
                            const sheet = media.transform(user);
                            const trim = page.boundaries.TrimBox.transform(user);
                            yield* page.paint((register) => {
                                const operators = buildPrinterMarksOps([trim.minX - sheet.minX, trim.minY - sheet.minY, trim.maxX - sheet.minX, trim.maxY - sheet.minY], sheet.width, sheet.height, this, registration.length > 0, isTagged);
                                const marks = registration.reduce((content, space) => content.replaceAll('/CSReg', `/${register('ColorSpace', space)}`), operators);
                                return `1 0 0 1 ${PdfObject.operands([sheet.minX, sheet.minY])} cm\n${marks}`;
                            });
                        }),
                        pages,
                    )
                    .pipe(Stream.runDrain),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PrinterMarks };
