import { Point } from '@rasm/vector/primitives/point';
import { Array, Duration, Effect, Layer, Match, Number, Option, Order, RcMap, Record, Schema, Struct } from 'effect';
import type { DocumentBlock, DocumentItem, DocumentOptions, DocumentScript, LayoutLabel, ModelPathOptions, ModelPreset, PaddleOcrService, PaddleOptions, QuarterTurn } from 'ppu-paddle-ocr/web';
import type { Raster } from '#/content/raster';
import { PdfError } from '#/errors';
import { Recognition } from '#/ocr/recognition';
import { Recognizer } from '#/ocr/recognizer';

// --- [VALUES] --------------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'paddle' } as const satisfies PdfError['reason'];
const FURNITURE: ReadonlySet<LayoutLabel | 'unassigned'> = new Set(['header', 'header_image', 'footer', 'footer_image', 'number'] satisfies readonly LayoutLabel[]);
const SCRIPTS = new Intl.DisplayNames('en', { type: 'script' });
const VERSION = /^v(?<version>\d+)-/v;
const SPACE = /^\s+$/v;
const DEGREES = Math.PI / 180;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRecognition = Schema.decodeEffect(Recognition);

const decodeLines = (held: readonly (readonly Pick<DocumentItem, 'text' | 'box' | 'confidence'>[])[], rotation: QuarterTurn, skew: number): readonly (typeof Recognition.Line.Encoded)[] =>
    held.flatMap((line) => {
        const found = line.flatMap(({ text, box: { x, y, width, height }, confidence }) => {
            const center = Point.of(x + width / 2, y + height / 2);
            const extents = (along: Point) => {
                const cos = Math.abs(along.x);
                const sin = Math.abs(along.y);
                const determinant = cos ** 2 - sin ** 2;
                return { along, length: (width * cos - height * sin) / determinant, thickness: (height * cos - width * sin) / determinant };
            };
            const { along, length, thickness } = Option.liftPredicate(extents(Point.polar((rotation + skew) * DEGREES, 1)), ({ length: long, thickness: thick }) => [long, thick].every((extent) => Number.Number.isFinite(extent) && extent >= 0)).pipe(
                Option.getOrElse(() => extents(Point.of(Math.round(Math.cos(rotation * DEGREES)), Math.round(Math.sin(rotation * DEGREES))))),
            );
            const corner = (forward: number, down: number) => Point.add(center, Point.add(Point.scale(along, (forward * length) / 2), Point.scale(Point.perpendicular(along), (down * thickness) / 2)));
            const upperLeft = corner(-1, -1);
            const upperRight = corner(1, -1);
            const lowerLeft = corner(-1, 1);
            const lowerRight = corner(1, 1);
            const graphemes = Recognition.graphemes(text);
            return Array.isReadonlyArrayNonEmpty(graphemes)
                ? Array.groupWith(graphemes, (next, head) => SPACE.test(next.text) === SPACE.test(head.text))
                      .filter((group) => !SPACE.test(Array.headNonEmpty(group).text))
                      .map((group) => {
                          const start = Array.min(Array.map(group, Struct.get('slot')), Order.Number) / graphemes.length;
                          const end = (Array.max(Array.map(group, Struct.get('slot')), Order.Number) + 1) / graphemes.length;
                          return { text: group.map(Struct.get('text')).join(''), quad: { upperLeft: Point.lerp(upperLeft, upperRight, start), upperRight: Point.lerp(upperLeft, upperRight, end), lowerLeft: Point.lerp(lowerLeft, lowerRight, start), lowerRight: Point.lerp(lowerLeft, lowerRight, end) }, confidence };
                      })
                : [];
        });
        return Array.isReadonlyArrayNonEmpty(found) ? [{ words: found, confidence: Number.sumAll(line.map(Struct.get('confidence'))) / line.length }] : [];
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const PaddleEngine = {
    layer:
        (engine: () => Promise<{ readonly PaddleOcrService: new (options: PaddleOptions) => Pick<InstanceType<typeof PaddleOcrService>, 'initialize' | 'destroy' | 'recognizeDocumentPage'>; readonly MODEL_PRESETS: Readonly<Record<ModelPreset, unknown>> }>) =>
        (settings: Omit<PaddleOptions, 'model' | 'document'> & { readonly model: ModelPathOptions & Required<Pick<ModelPathOptions, 'detection' | 'recognition' | 'charactersDictionary' | 'layout'>>; readonly document?: Omit<DocumentOptions, 'enabled' | 'scripts'> }): Layer.Layer<Recognizer, PdfError> =>
            Layer.effect(
                Recognizer,
                Effect.gen(function* () {
                    const paddle = yield* Effect.tryPromise({ try: engine, catch: PdfError.from({ _tag: 'Unavailable' }, 'ppu-paddle-ocr') });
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
                            Effect.acquireRelease(Effect.try({ try: () => new paddle.PaddleOcrService({ ...settings, document: { ...settings.document, enabled: true, scripts: [...scripts] } }), catch: PdfError.from(ENGINE, 'paddle service') }), (service) => Effect.promise(() => service.destroy())).pipe(
                                Effect.tap((service) => Effect.tryPromise({ try: () => service.initialize(), catch: PdfError.from(ENGINE, 'paddle models') })),
                            ),
                        idleTimeToLive: Duration.infinity,
                    });
                    yield* RcMap.get(services, []);
                    return {
                        recognize: Effect.fn('Recognizer.recognize')(function* (raster: Raster, { languages }: { readonly languages: readonly Intl.Locale[] }) {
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
                            const { blocks, rotation, skew } = yield* Effect.tryPromise({ try: () => service.recognizeDocumentPage(Struct.pick(raster, ['data', 'width', 'height'])), catch: PdfError.from(ENGINE, 'page recognition') });
                            return yield* decodeRecognition({
                                ...Struct.omit(raster, ['data']),
                                rotation,
                                blocks: blocks.map(
                                    Match.type<DocumentBlock>().pipe(
                                        Match.withReturnType<typeof Recognition.Block.Encoded>(),
                                        Match.discriminatorsExhaustive('type')({
                                            text: ({ label, lines }) => ({ _tag: FURNITURE.has(label) ? 'Artifact' : 'Paragraph', lines: decodeLines(lines, rotation, skew) }),
                                            heading: ({ level, lines }) => ({ _tag: 'Heading', level, lines: decodeLines(lines, rotation, skew) }),
                                            code: ({ lines }) => ({ _tag: 'Code', lines: decodeLines(lines, rotation, skew) }),
                                            figure: ({ lines }) => ({ _tag: 'Figure', lines: decodeLines(lines, rotation, skew) }),
                                            table: ({ cells }) => ({ _tag: 'Table', cells: cells.map((cell) => ({ ...Struct.renameKeys(cell, { box: 'bounds' }), lines: decodeLines(cell.lines, rotation, skew) })) }),
                                            formula: ({ latex, box, confidence }) => ({ _tag: 'Formula', latex: Option.some(latex), lines: decodeLines([[{ text: latex, box, confidence }]], rotation, skew) }),
                                        }),
                                    ),
                                ),
                            }).pipe(Effect.mapError(PdfError.from(ENGINE, 'page recognition')));
                        }, Effect.scoped),
                    };
                }),
            ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { PaddleEngine };
