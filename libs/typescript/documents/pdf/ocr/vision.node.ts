import { Vision } from '@rasm/darwin/frameworks/vision';
import { Array, Effect, Layer, Schema } from 'effect';
import { PdfError } from '#/errors';
import { Recognition } from '#/ocr/recognition';
import { Recognizer } from '#/ocr/recognizer';

// --- [COMPOSITION] ---------------------------------------------------------------------

const RecognizerVision = ({ words = [], level = 'Accurate' }: { readonly request: 'Text'; readonly words?: readonly string[]; readonly level?: Parameters<Vision['Service']['recognizeText']>[1]['level'] }): Layer.Layer<Recognizer, never, Vision> =>
    Layer.effect(
        Recognizer,
        Vision.useSync((vision) => ({
            recognize: Effect.fn('Recognizer.recognize')(function* (...[bitmap, { languages }]: Parameters<Recognizer['Service']['recognize']>) {
                const lines = yield* vision.recognizeText(bitmap, { languages, words, level }).pipe(
                    Effect.catchReason(
                        'PlatformError',
                        'BadArgument',
                        (_, error) => PdfError.of({ _tag: 'Unsupported', engine: 'vision' }, 'page recognition')(error),
                        (_, error) => PdfError.of({ _tag: 'Engine', engine: 'vision' }, 'page recognition')(error),
                    ),
                );
                return yield* Schema.decodeEffect(Recognition)({
                    width: bitmap.width,
                    height: bitmap.height,
                    rotation: 0,
                    blocks: lines.flatMap(({ confidence, words: held }): readonly (typeof Recognition.Block.Encoded)[] => (Array.isReadonlyArrayNonEmpty(held) ? [{ _tag: 'Paragraph', lines: [{ confidence, words: Array.map(held, (word) => ({ ...word, confidence })) }] }] : [])),
                }).pipe(Effect.mapError(PdfError.of({ _tag: 'Engine', engine: 'vision' }, 'page recognition')));
            }),
        })),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { RecognizerVision };
