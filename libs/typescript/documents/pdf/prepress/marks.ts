import { Box } from '@rasm/vector/primitives/box';
import { Transform } from '@rasm/vector/primitives/transform';
import { Effect, Option, Record, Result, Struct } from 'effect';
import type { PageBox, PDFDocument } from 'mupdf';
import { buildPrinterMarksOps, type PrinterMarksOptions, type PrintOptions, resolvePrintBoxes, validatePrintOptions } from 'pdfnative';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { PdfObject } from '#/pdf-object';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REGISTRATION = { CSReg: ['Separation', 'All', 'DeviceCMYK', { FunctionType: 2, Domain: [0, 1], C0: [0, 0, 0, 0], C1: [1, 1, 1, 1], N: 1 }] } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const boxes = (media: Box, print: PrintOptions, tagged?: Parameters<typeof validatePrintOptions>[3]): Result.Result<Record<PageBox, Box>, PdfError> =>
    Result.try({
        try: () => {
            validatePrintOptions(print, media.width, media.height, tagged);
            return resolvePrintBoxes(print, media.width, media.height).trim;
        },
        catch: PdfError.from({ _tag: 'Engine', engine: 'pdfnative' }, 'print boxes'),
    }).pipe(
        Result.map((trim) => {
            const placed = ([minX, minY, maxX, maxY]: readonly [number, number, number, number]) => Box.fromBounds({ minX: media.x + minX, minY: media.y + minY, maxX: media.x + maxX, maxY: media.y + maxY });
            const crop = Option.fromUndefinedOr(print.cropBox).pipe(
                Option.map(placed),
                Option.getOrElse(() => media),
            );
            return {
                MediaBox: media,
                CropBox: crop,
                BleedBox: Option.fromUndefinedOr(print.bleedBox).pipe(
                    Option.map(placed),
                    Option.orElse(() => Option.as(Option.fromUndefinedOr(print.bleed), media)),
                    Option.getOrElse(() => crop),
                ),
                TrimBox: Option.fromNullOr(trim).pipe(
                    Option.map(placed),
                    Option.getOrElse(() => crop),
                ),
                ArtBox: Option.fromUndefinedOr(print.artBox).pipe(
                    Option.map(placed),
                    Option.getOrElse(() => crop),
                ),
            };
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Marks = {
    boxes,
    add: Effect.fn('Marks.add')(function* (document: PDFDocument, { bleed, ...options }: PrinterMarksOptions & { readonly bleed?: number } = {}) {
        const catalog = document.getTrailer().get('Root');
        const registration = PdfObject.entries(catalog.get('OutputIntents'))
            .map(([, intent]) => intent.get('DestOutputProfile', 'N'))
            .filter((components) => components.isNumber())
            .every((components) => components.asNumber() === REGISTRATION.CSReg[3].C1.length);
        const artifact = catalog.get('MarkInfo', 'Marked').asBoolean();
        yield* Effect.forEach(
            Document.indices(document),
            Effect.fnUntraced(function* (index) {
                const page = yield* Document.page(document, index).pipe(Effect.catchTag('NoSuchElementError', Effect.die));
                const subject = `page ${index + 1} printer's marks`;
                const object = page.getObject();
                const [a, b, c, d, e, f] = page.getTransform();
                const user = yield* Effect.fromOption(Transform.make({ a, b, c, d, e, f }).inverse(), () => PdfError.of({ _tag: 'Malformed' }, subject));
                const read = (box: PageBox) => user.applyBox(Document.box.get(page.getBounds(box)));
                const media = read('MediaBox');
                const derived = yield* Effect.fromOption(Option.fromUndefinedOr(bleed), () => PdfError.of({ _tag: 'Missing' }, `${subject} TrimBox`)).pipe(
                    Effect.flatMap((inset) => Effect.fromResult(boxes(media, { bleed: inset }))),
                    Effect.when(Effect.sync(() => object.getInheritable('TrimBox').isNull())),
                );
                const trim = Option.match(derived, { onNone: () => read('TrimBox'), onSome: Struct.get('TrimBox') });
                const operators = yield* Effect.try({
                    try: () => buildPrinterMarksOps([trim.minX - media.minX, trim.minY - media.minY, trim.maxX - media.minX, trim.maxY - media.minY], media.width, media.height, options, registration, artifact),
                    catch: PdfError.from({ _tag: 'Engine', engine: 'pdfnative' }, subject),
                });
                yield* Effect.try({
                    try: () => {
                        const resources = object.getInheritable('Resources');
                        const contents = object.get('Contents');
                        const origin = [1, 0, 0, 1, media.minX, media.minY].map((operand) => document.newReal(operand).toString()).join(' ');
                        Record.toEntries<string, unknown>({
                            ...Option.match(derived, { onNone: () => ({}), onSome: (fitted) => Record.map(Struct.pick(fitted, ['TrimBox', 'BleedBox']), (bounds) => Document.box.set(bounds)) }),
                            Contents: [document.addStream('q\n', {}), ...PdfObject.items(contents).filter((stream) => stream.isStream()), document.addStream(`\nQ\nq ${origin} cm\n${operators}\nQ\n`, {})],
                            ...(registration && resources.get('ColorSpace', 'CSReg').isNull() ? { Resources: { ...Record.fromEntries(PdfObject.entries(resources)), ColorSpace: { ...Record.fromEntries(PdfObject.entries(resources.get('ColorSpace'))), ...REGISTRATION } } } : {}),
                        }).forEach(([key, value]) => {
                            object.put(key, value);
                        });
                    },
                    catch: PdfError.from({ _tag: 'Engine', engine: 'mupdf' }, subject),
                });
            }, Effect.scoped),
            { discard: true },
        );
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Marks };
