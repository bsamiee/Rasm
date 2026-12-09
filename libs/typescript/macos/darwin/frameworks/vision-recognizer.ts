import { PdfError } from '@rasm/pdf/errors';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { Array, Effect, Layer, Match, Schema } from 'effect';
import { Vision } from '#/frameworks/vision';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'vision' } as const satisfies PdfError['reason'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const line = ({ confidence, words }: { readonly confidence: number; readonly words: Array.NonEmptyReadonlyArray<Omit<typeof Recognition.Word.Encoded, 'confidence'>> }): typeof Recognition.Line.Encoded => ({ confidence, words: Array.map(words, (word) => ({ ...word, confidence })) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const VisionRecognizer = (options: typeof Recognizer.VisionOptions.Type): Layer.Layer<Recognizer, PdfError> =>
    Layer.effect(
        Recognizer,
        Vision.useSync((vision) => ({
            recognize: Effect.fn('Recognizer.recognize')(function* (...[bitmap, { languages }]: Parameters<Recognizer['Service']['recognize']>) {
                const blocks = yield* Match.value(options).pipe(
                    Match.discriminatorsExhaustive('request')({
                        Text: ({ words = [], level = 'Accurate' }) =>
                            Effect.map(
                                vision.recognizeText(bitmap, { languages, words, level }),
                                Array.flatMap(({ confidence, words: held }): readonly (typeof Recognition.Block.Encoded)[] => (Array.isReadonlyArrayNonEmpty(held) ? [{ _tag: 'Paragraph', lines: [line({ confidence, words: held })] }] : [])),
                            ),
                        Documents: ({ words = [] }) =>
                            Effect.map(vision.recognizeDocument(bitmap, { languages, words }), ({ blocks: held }) =>
                                held.map(
                                    Match.type<(typeof held)[number]>().pipe(
                                        Match.withReturnType<typeof Recognition.Block.Encoded>(),
                                        Match.tagsExhaustive({
                                            title: ({ lines }) => ({ _tag: 'Heading', level: 1, lines: lines.map(line) }),
                                            paragraph: ({ lines }) => ({ _tag: 'Paragraph', lines: lines.map(line) }),
                                            list: ({ items }) => ({ _tag: 'List', items: items.map((lines) => lines.map(line)) }),
                                            table: ({ cells }) => ({
                                                _tag: 'Table',
                                                cells: cells.map(({ rows: [row, last], columns: [column, end], bounds, lines }) => ({ row, column, rowSpan: last - row + 1, columnSpan: end - column + 1, header: false, bounds, lines: lines.map(line) })),
                                            }),
                                        }),
                                    ),
                                ),
                            ),
                    }),
                    Effect.catchReason(
                        'PlatformError',
                        'BadArgument',
                        (_, error) => Effect.fail(PdfError.of({ _tag: 'Unsupported', engine: 'vision' }, 'page recognition', error)),
                        (_, error) => Effect.fail(PdfError.of(ENGINE, 'page recognition', error)),
                    ),
                );
                return yield* Schema.decodeEffect(Recognition)({ width: bitmap.width, height: bitmap.height, rotation: 0, blocks }).pipe(Effect.mapError(PdfError.from(ENGINE, 'page recognition')));
            }),
        })),
    ).pipe(
        Layer.provide(Vision.layer),
        Layer.catchTag('PlatformError', (error) => Effect.fail(PdfError.of(ENGINE, 'recognizer', error)).pipe((effect) => Layer.effect(Recognizer, effect))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { VisionRecognizer };
