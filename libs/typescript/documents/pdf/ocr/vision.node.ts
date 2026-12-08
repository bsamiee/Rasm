import { Vision } from '@rasm/darwin/frameworks/vision';
import { Array, Effect, Layer, Match, Schema } from 'effect';
import { PdfError } from '#/errors';
import { Recognition } from '#/ocr/recognition';
import { Recognizer } from '#/ocr/recognizer';

// --- [OPERATIONS] ----------------------------------------------------------------------

const line = ({ confidence, words }: { readonly confidence: number; readonly words: Array.NonEmptyReadonlyArray<Omit<typeof Recognition.Word.Encoded, 'confidence'>> }): typeof Recognition.Line.Encoded => ({ confidence, words: Array.map(words, (word) => ({ ...word, confidence })) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const RecognizerVision = (options: { readonly request: 'Text'; readonly words?: readonly string[]; readonly level?: Parameters<Vision['Service']['recognizeText']>[1]['level'] } | { readonly request: 'Documents'; readonly words?: readonly string[] }): Layer.Layer<Recognizer, never, Vision> =>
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
                        (_, error) => PdfError.of({ _tag: 'Unsupported', engine: 'vision' }, 'page recognition')(error),
                        (_, error) => PdfError.of({ _tag: 'Engine', engine: 'vision' }, 'page recognition')(error),
                    ),
                );
                return yield* Schema.decodeEffect(Recognition)({ width: bitmap.width, height: bitmap.height, rotation: 0, blocks }).pipe(Effect.mapError(PdfError.of({ _tag: 'Engine', engine: 'vision' }, 'page recognition')));
            }),
        })),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { RecognizerVision };
