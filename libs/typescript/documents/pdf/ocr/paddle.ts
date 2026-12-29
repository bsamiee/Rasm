import { Point } from '@rasm/vector/primitives/point';
import { Array, Duration, Effect, Layer, Match, Number, Option, Order, RcMap, Record, Schema, Struct } from 'effect';
import { Transferable } from 'effect/workers';
import type { Raster } from '#/content/raster';
import { PdfError } from '#/errors';
import { Recognition } from '#/ocr/recognition';
import { Recognizer } from '#/ocr/recognizer';
import type { DocumentBlock, DocumentItem, DocumentOptions, DocumentScript, LayoutLabel, ModelPathOptions, ModelPreset, PaddleOptions, QuarterTurn } from '#ppu-paddle-ocr';

// --- [VALUES] --------------------------------------------------------------------------

const FAILED = { _tag: 'Failed', engine: 'paddle' } as const satisfies PdfError['reason'];
const FURNITURE: ReadonlySet<LayoutLabel | 'unassigned'> = new Set(['header', 'header_image', 'footer', 'footer_image', 'number'] satisfies readonly LayoutLabel[]);
const SCRIPTS = new Intl.DisplayNames('en', { type: 'script' });
const VERSION = /^v(?<version>\d+)-/v;
const SPACE = /^\s+$/v;
const OPENING = /^[\p{Pi}\p{Ps}]$/v;
const UNSPACED = /[\p{Ideographic}\p{scx=Hiragana}\p{scx=Katakana}\p{scx=Khmer}\p{scx=Lao}\p{scx=Myanmar}\p{scx=Thai}]/v;
const DEGREES = Math.PI / 180;

// --- [TYPES] ---------------------------------------------------------------------------

const Model = Schema.Union([Schema.String, Schema.instanceOf(ArrayBuffer).pipe(Transferable.schema(Array.empty))]);

const Options = Schema.Struct({ model: Schema.StructWithRest(Schema.Struct(Struct.Record(['detection', 'recognition', 'charactersDictionary', 'layout'], Model)), [Schema.Record(Schema.String, Model)]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRecognition = Schema.decodeEffect(Recognition);

const segmentWords = (text: string, segmenter: Intl.Segmenter) => {
    const [, starts] = Array.mapAccum(segmenter.segment(text), '', (before, { segment, index, isWordLike = false }) => {
        const begins = before !== '' && (isWordLike || OPENING.test(segment)) && UNSPACED.test(`${before}${segment}`);
        const precedingWord = begins || SPACE.test(segment) ? '' : before;
        return [isWordLike ? segment : precedingWord, begins ? [index] : []] as const;
    });
    const divisions = new Set(starts.flat());
    const [, graphemes] = Array.mapAccum(Recognition.graphemes(text), { offset: 0, word: 0 }, (state, grapheme) => {
        const word = divisions.has(state.offset) ? state.word + 1 : state.word;
        return [
            { offset: state.offset + grapheme.text.length, word },
            { ...grapheme, word, blank: SPACE.test(grapheme.text) },
        ] as const;
    });
    return Array.isReadonlyArrayNonEmpty(graphemes) ? Array.groupWith(graphemes, (next, head) => next.word === head.word && next.blank === head.blank).map((group, index, groups) => ({ group, blank: Array.headNonEmpty(group).blank, isJoined: groups[index + 1]?.[0].blank === false, length: graphemes.length })) : [];
};

const decodeLines =
    (segmenter: Intl.Segmenter, rotation: QuarterTurn, skew: number) =>
    (lines: readonly (readonly Pick<DocumentItem, 'text' | 'box' | 'confidence'>[])[]): readonly (typeof Recognition.Line.Encoded)[] =>
        lines.flatMap((line) => {
            const words = line.flatMap(({ text, box: { x, y, width, height }, confidence }) => {
                const center = Point.of(x + width / 2, y + height / 2);
                const extents = (direction: Point) => {
                    const cos = Math.abs(direction.x);
                    const sin = Math.abs(direction.y);
                    const determinant = cos ** 2 - sin ** 2;
                    return { direction, length: (width * cos - height * sin) / determinant, thickness: (height * cos - width * sin) / determinant };
                };
                const { direction, length, thickness } = Option.liftPredicate(extents(Point.polar((rotation + skew) * DEGREES, 1)), ({ length: long, thickness: thick }) => [long, thick].every((extent) => Number.Number.isFinite(extent) && extent >= 0)).pipe(
                    Option.getOrElse(() => extents(Point.of(Math.round(Math.cos(rotation * DEGREES)), Math.round(Math.sin(rotation * DEGREES))))),
                );
                const corner = (forward: number, down: number) => Point.add(center, Point.add(Point.scale(direction, (forward * length) / 2), Point.scale(Point.perpendicular(direction), (down * thickness) / 2)));
                const upperLeft = corner(-1, -1);
                const upperRight = corner(1, -1);
                const lowerLeft = corner(-1, 1);
                const lowerRight = corner(1, 1);
                return segmentWords(text, segmenter).flatMap(({ group, blank, isJoined, length: count }) => {
                    const slots = Array.map(group, Struct.get('slot'));
                    const start = Array.min(slots, Order.Number) / count;
                    const end = (Array.max(slots, Order.Number) + 1) / count;
                    return blank
                        ? []
                        : [{ text: group.map(Struct.get('text')).join(''), quad: { upperLeft: Point.lerp(upperLeft, upperRight, start), upperRight: Point.lerp(upperLeft, upperRight, end), lowerLeft: Point.lerp(lowerLeft, lowerRight, start), lowerRight: Point.lerp(lowerLeft, lowerRight, end) }, confidence, isJoined }];
                });
            });
            return Array.isReadonlyArrayNonEmpty(words) ? [{ words, confidence: Number.sumAll(line.map(Struct.get('confidence'))) / line.length }] : [];
        });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Paddle = {
    Options,
    layer: (settings: Omit<PaddleOptions, 'model' | 'document'> & { readonly model: ModelPathOptions & Required<Pick<ModelPathOptions, 'detection' | 'recognition' | 'charactersDictionary' | 'layout'>>; readonly document?: Omit<DocumentOptions, 'enabled' | 'scripts'> }): Layer.Layer<Recognizer, PdfError> =>
        Layer.effect(
            Recognizer,
            Effect.gen(function* () {
                const paddle = yield* Effect.tryPromise({ try: () => import('#ppu-paddle-ocr'), catch: PdfError.from({ _tag: 'Unavailable' }, 'ppu-paddle-ocr') });
                const presets: readonly DocumentScript[] = Array.sortWith(
                    [...Record.keys(paddle.MODEL_PRESETS), 'hebrew' satisfies Exclude<DocumentScript, ModelPreset>],
                    (preset) =>
                        Option.fromNullishOr(VERSION.exec(preset)?.groups?.['version']).pipe(
                            Option.flatMap(Number.parse),
                            Option.getOrElse(() => 0),
                        ),
                    Order.flip(Order.Number),
                );
                const byScript = new Map(presets.toReversed().flatMap((preset) => preset.split('-').map((name) => [name, preset] as const)));
                const services = yield* RcMap.make({
                    lookup: (scripts: readonly DocumentScript[]) =>
                        Effect.acquireRelease(Effect.try({ try: () => new paddle.PaddleOcrService({ ...settings, document: { ...settings.document, enabled: true, scripts: [...scripts] } }), catch: PdfError.from(FAILED, 'paddle service') }), (service) => Effect.promise(() => service.destroy())).pipe(
                            Effect.tap((service) => Effect.tryPromise({ try: () => service.initialize(), catch: PdfError.from(FAILED, 'paddle models') })),
                        ),
                    idleTimeToLive: Duration.infinity,
                });
                yield* RcMap.get(services, []);
                return {
                    recognize: Effect.fn('Recognizer.recognize')(function* (raster: Raster, { languages }: Pick<typeof Recognition.Options.Type, 'languages'>) {
                        const service = yield* RcMap.get(
                            services,
                            Array.sort(
                                Array.dedupe(
                                    languages.flatMap((language) =>
                                        Option.fromUndefinedOr(language.maximize().script).pipe(
                                            Option.flatMapNullishOr((script) => SCRIPTS.of(script)?.toLowerCase()),
                                            Option.flatMapNullishOr((name) => byScript.get(name)),
                                            Option.toArray,
                                        ),
                                    ),
                                ),
                                Order.String,
                            ),
                        );
                        const { blocks, rotation, skew } = yield* Effect.tryPromise({ try: () => service.recognizeDocumentPage(Struct.pick(raster, ['data', 'width', 'height'])), catch: PdfError.from(FAILED, 'page recognition') });
                        const decode = decodeLines(new Intl.Segmenter(languages, { granularity: 'word' }), rotation, skew);
                        return yield* decodeRecognition({
                            ...Struct.omit(raster, ['data']),
                            rotation,
                            blocks: blocks.map(
                                Match.type<DocumentBlock>().pipe(
                                    Match.withReturnType<typeof Recognition.Block.Encoded>(),
                                    Match.discriminatorsExhaustive('type')({
                                        text: ({ label, lines }) => ({ _tag: FURNITURE.has(label) ? 'Artifact' : 'Paragraph', lines: decode(lines) }),
                                        heading: ({ level, lines }) => ({ _tag: 'Heading', level, lines: decode(lines) }),
                                        code: ({ lines }) => ({ _tag: 'Code', lines: decode(lines) }),
                                        figure: ({ lines }) => ({ _tag: 'Figure', lines: decode(lines) }),
                                        table: ({ cells }) => ({ _tag: 'Table', cells: cells.map((cell) => ({ ...Struct.renameKeys(cell, { box: 'bounds' }), lines: decode(cell.lines) })) }),
                                        formula: ({ latex, box, confidence }) => ({ _tag: 'Formula', latex: Option.some(latex), lines: decode([[{ text: latex, box, confidence }]]) }),
                                    }),
                                ),
                            ),
                        }).pipe(Effect.mapError(PdfError.from(FAILED, 'page recognition')));
                    }, Effect.scoped),
                };
            }),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paddle };
