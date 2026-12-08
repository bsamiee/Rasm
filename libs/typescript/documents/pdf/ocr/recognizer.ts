import { Point } from '@rasm/vector/primitives/point';
import { Array, Context, Duration, Effect, Layer, Match, Number, Option, Order, RcMap, Record, Schema, Struct, Tuple } from 'effect';
import type { Box, DocumentBlock, DocumentItem, DocumentOptions, DocumentResult, DocumentScript, LayoutLabel, ModelPathOptions, ModelPreset, PaddleOcrService, PaddleOptions, QuarterTurn } from 'ppu-paddle-ocr/web';
import type { Raster } from '#/content/raster';
import { PdfError } from '#/errors';
import { Recognition } from '#/ocr/recognition';

// --- [TYPES] ---------------------------------------------------------------------------

type Item = Pick<DocumentItem, 'text' | 'box' | 'confidence'>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'paddle' } as const satisfies PdfError['reason'];
const FURNITURE: ReadonlySet<LayoutLabel | 'unassigned'> = new Set(['header', 'header_image', 'footer', 'footer_image', 'number'] satisfies readonly LayoutLabel[]);
const SCRIPTS = new Intl.DisplayNames('en', { type: 'script' });
const VERSION = /^v(?<version>\d+)-/u;
const SPACE = /^\s+$/u;
const DEGREES = Math.PI / 180;

// --- [SERVICES] ------------------------------------------------------------------------

class Recognizer extends Context.Service<Recognizer, { readonly recognize: (bitmap: typeof Raster.Bitmap.Type, options: { readonly languages: readonly Intl.Locale[] }) => Effect.Effect<Recognition, PdfError> }>()('@rasm/pdf/ocr/recognizer') {
    // --- [CONSTRUCTORS]

    static readonly layerPaddle =
        (engine: () => Promise<{ readonly PaddleOcrService: new (options: PaddleOptions) => Pick<InstanceType<typeof PaddleOcrService>, 'initialize' | 'destroy' | 'recognizeDocumentPage'>; readonly MODEL_PRESETS: Readonly<Record<ModelPreset, unknown>> }>) =>
        (settings: Omit<PaddleOptions, 'model' | 'document'> & { readonly model: ModelPathOptions & Required<Pick<ModelPathOptions, 'detection' | 'recognition' | 'charactersDictionary' | 'layout'>>; readonly document?: Omit<DocumentOptions, 'enabled' | 'scripts'> }): Layer.Layer<Recognizer, PdfError> =>
            Layer.effect(
                Recognizer,
                Effect.gen(function* () {
                    const paddle = yield* Effect.tryPromise({ try: engine, catch: PdfError.of({ _tag: 'Unavailable' }, 'paddle') });
                    const presets: readonly DocumentScript[] = Array.sortWith(
                        [...Record.keys(paddle.MODEL_PRESETS), 'hebrew' satisfies Exclude<DocumentScript, ModelPreset>],
                        (preset) =>
                            Option.fromNullishOr(VERSION.exec(preset)?.groups?.['version']).pipe(
                                Option.flatMap(Number.parse),
                                Option.getOrElse(() => 0),
                            ),
                        Order.flip(Order.Number),
                    );
                    const services = yield* RcMap.make({
                        lookup: (scripts: readonly DocumentScript[]) =>
                            Effect.acquireRelease(Effect.try({ try: () => new paddle.PaddleOcrService({ ...settings, document: { ...settings.document, enabled: true, scripts: [...scripts] } }), catch: PdfError.of(ENGINE, 'paddle service') }), (service) => Effect.promise(() => service.destroy())).pipe(
                                Effect.tap((service) => Effect.tryPromise({ try: () => service.initialize(), catch: PdfError.of(ENGINE, 'paddle models') })),
                            ),
                        idleTimeToLive: Duration.infinity,
                    });
                    yield* RcMap.get(services, []);
                    return {
                        recognize: Effect.fn('Recognizer.recognize')(function* (bitmap: typeof Raster.Bitmap.Type, { languages }: { readonly languages: readonly Intl.Locale[] }) {
                            const service = yield* RcMap.get(
                                services,
                                Array.sort(
                                    Array.dedupe(
                                        languages.flatMap((language) =>
                                            Option.fromUndefinedOr(language.maximize().script).pipe(
                                                Option.flatMapNullishOr((script) => SCRIPTS.of(script)?.toLowerCase()),
                                                Option.flatMap((name) => Array.findFirst(presets, (preset) => preset.split('-').includes(name))),
                                                Option.toArray,
                                            ),
                                        ),
                                    ),
                                    Order.String,
                                ),
                            );
                            const result = yield* Effect.tryPromise({ try: () => service.recognizeDocumentPage(Struct.pick(bitmap, ['data', 'width', 'height'])), catch: PdfError.of(ENGINE, 'page recognition') });
                            return yield* Schema.decodeEffect(Recognition)(Recognizer.#decode(result, bitmap)).pipe(Effect.mapError(PdfError.of(ENGINE, 'page recognition')));
                        }, Effect.scoped),
                    };
                }),
            );
    static readonly layerPaddleWeb = Recognizer.layerPaddle(() => import('ppu-paddle-ocr/web'));

    // --- [PADDLE]

    static readonly #decode = ({ blocks, rotation, skew }: DocumentResult, { width, height }: typeof Raster.Bitmap.Type): typeof Recognition.Encoded => {
        const lines = (held: readonly (readonly Item[])[]): readonly (typeof Recognition.Line.Encoded)[] =>
            held.flatMap((line) => {
                const words = line.flatMap((item) => Recognizer.#words(item, rotation, skew));
                return Array.isReadonlyArrayNonEmpty(words) ? [{ words, confidence: Number.sumAll(line.map(Struct.get('confidence'))) / line.length }] : [];
            });
        return {
            width,
            height,
            rotation,
            blocks: blocks.map(
                Match.type<DocumentBlock>().pipe(
                    Match.withReturnType<typeof Recognition.Block.Encoded>(),
                    Match.discriminatorsExhaustive('type')({
                        text: ({ label, lines: held }) => ({ _tag: FURNITURE.has(label) ? 'Artifact' : 'Paragraph', lines: lines(held) }),
                        heading: ({ level, lines: held }) => ({ _tag: 'Heading', level, lines: lines(held) }),
                        code: ({ lines: held }) => ({ _tag: 'Code', lines: lines(held) }),
                        figure: ({ lines: held }) => ({ _tag: 'Figure', lines: lines(held) }),
                        table: ({ cells }) => ({ _tag: 'Table', cells: cells.map((cell) => ({ ...Struct.renameKeys(cell, { box: 'bounds' }), lines: lines(cell.lines) })) }),
                        formula: ({ latex, box, confidence }) => ({ _tag: 'Formula', latex: Option.some(latex), lines: lines([[{ text: latex, box, confidence }]]) }),
                    }),
                ),
            ),
        };
    };

    static readonly #words = ({ text, box, confidence }: Item, turn: QuarterTurn, skew: number): readonly (typeof Recognition.Word.Encoded)[] => {
        const { upperLeft, upperRight, lowerLeft, lowerRight } = Recognizer.#quad(box, turn, skew);
        const graphemes = Recognition.graphemes(text);
        return Array.match(graphemes, {
            onEmpty: Array.empty,
            onNonEmpty: (held) =>
                Array.groupWith(held, (next, head) => SPACE.test(next.text) === SPACE.test(head.text))
                    .filter((group) => !SPACE.test(Array.headNonEmpty(group).text))
                    .map((group) => {
                        const start = Array.min(Array.map(group, Struct.get('slot')), Order.Number) / held.length;
                        const end = (Array.max(Array.map(group, Struct.get('slot')), Order.Number) + 1) / held.length;
                        return {
                            text: group.map(Struct.get('text')).join(''),
                            quad: { upperLeft: Point.lerp(upperLeft, upperRight, start), upperRight: Point.lerp(upperLeft, upperRight, end), lowerLeft: Point.lerp(lowerLeft, lowerRight, start), lowerRight: Point.lerp(lowerLeft, lowerRight, end) },
                            confidence,
                        };
                    }),
        });
    };

    static readonly #quad = ({ x, y, width, height }: Box, turn: QuarterTurn, skew: number) => {
        const center = Point.of(x + width / 2, y + height / 2);
        const extents = (along: Point) => {
            const cos = Math.abs(along.x);
            const sin = Math.abs(along.y);
            const determinant = cos ** 2 - sin ** 2;
            return { along, length: (width * cos - height * sin) / determinant, thickness: (height * cos - width * sin) / determinant };
        };
        const { along, length, thickness } = Option.liftPredicate(extents(Point.polar((turn + skew) * DEGREES, 1)), ({ length: long, thickness: thick }) => [long, thick].every((extent) => Number.Number.isFinite(extent) && extent >= 0)).pipe(
            Option.getOrElse(() => extents(Point.of(Math.round(Math.cos(turn * DEGREES)), Math.round(Math.sin(turn * DEGREES))))),
        );
        const corner = (forward: number, down: number) => Point.add(center, Point.add(Point.scale(along, (forward * length) / 2), Point.scale(Point.perpendicular(along), (down * thickness) / 2)));
        return { upperLeft: corner(-1, -1), upperRight: corner(1, -1), lowerLeft: corner(-1, 1), lowerRight: corner(1, 1) };
    };

    // --- [VISION]

    static readonly VisionOptions = Schema.Union([Schema.Struct({ request: Schema.Literal('Text'), level: Schema.optionalKey(Schema.Literals(['Accurate', 'Fast'])) }), Schema.Struct({ request: Schema.Literal('Documents') })]).mapMembers(
        Tuple.map(Schema.fieldsAssign({ words: Schema.String.pipe(Schema.Array, Schema.optionalKey) })),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Recognizer };
