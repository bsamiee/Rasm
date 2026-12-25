import { Color } from '@rasm/color/color';
import { Raster } from '@rasm/color/image/raster';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Effect, Function, Option, Path, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import type { Xml } from 'effect/encoding';
import { fontdb, type usvg } from 'resvg-napi';
import { nodeExtent, type Parsed, type ParseOptions, parse, parseAsync, renderPngAsync, renderRawAsync } from 'resvg-napi/helpers';
import { IconographyError } from '#/errors';
import type { IconFamily } from '#/family';
import { Frame } from '#/rendering/frame';
import { Ink } from '#/rendering/ink';
import { inkFromUsvg } from '#/rendering/ink-from-usvg.node';
import { PixelFit } from '#/rendering/pixel-fit';
import { Renderer } from '#/rendering/renderer';
import { IconTheme } from '#/rendering/theme';
import { Master } from '#/source/master';

// --- [VALUES] --------------------------------------------------------------------------

const INTRINSIC = Frame.cases.Intrinsic.make({});

// --- [TYPES] ---------------------------------------------------------------------------

type Rendition = typeof Renderer.Rendition.Type & { readonly dark?: IconTheme };

// --- [OPERATIONS] ----------------------------------------------------------------------

const Resvg = Renderer.driver(({ fonts = new fontdb.Database(), ...defaults }: { readonly fonts?: fontdb.Database } & Omit<ParseOptions, 'dpi' | 'fontdb' | 'fonts' | 'resourcesDir' | 'styleSheet'> = {}) =>
    Path.Path.pipe(
        Effect.map(({ dirname }) => {
            const settings = ({ sourcePath }: Master, theme?: IconTheme, dpi?: number): ParseOptions => ({
                ...defaults,
                fonts,
                ...Record.getSomes({ resourcesDir: Option.map(sourcePath, dirname) }),
                ...UndefinedOr.map(theme, (painted) => ({ styleSheet: painted.toCss() })),
                ...UndefinedOr.map(dpi, (resolution) => ({ dpi: resolution })),
            });
            const read = <A>(master: Master, theme: IconTheme | undefined, use: (tree: usvg.Tree) => Result.Result<A, IconographyError>) =>
                Result.try({ try: () => parse(master.source, settings(master, theme)), catch: IconographyError.from({ _tag: 'Render' }, master.subject) }).pipe(
                    Result.flatMap((document) => {
                        using tree = document.tree;
                        return Result.flatMap(complete(document, master.subject), () => use(tree));
                    }),
                );
            const inkOf = Function.memoize((master: Master) => {
                const names = master.classes.filter(isPartName);
                const roles = [Ink.Paint.cases.Current.make({}), ...names.map((name) => Ink.Paint.cases.Part.make({ name }))];
                const drawn = (offset: number) =>
                    read(master, IconTheme.make({ color: colorOf(offset), parts: Record.fromEntries(names.map((name, index) => [name, { color: colorOf(offset + 1 + index) }] as const)) }), (tree) =>
                        inkFromUsvg(tree, master, (paint) => (typeof paint === 'string' ? Ink.Paint.cases.Server.make({ kind: paint }) : (roles[keyOf(paint) - offset] ?? Ink.Paint.cases.Fixed.make({ color: colorOf(keyOf(paint)) })))),
                    );
                return Result.map(Result.all([drawn(0), drawn(roles.length)]), ([first, second]) => Ink.make({ ...first, layers: Array.zipWith(first.layers, second.layers, (layer, other) => (Ink.Paint.guards.Fixed(layer.paint) ? layer : other)) }));
            });
            const compose = Effect.fnUntraced(function* (icon: IconFamily, { frame = INTRINSIC, dpi }: Rendition, style: Option.Option<string>) {
                const { artwork, place } = Frame.layout(frame);
                const master = icon.select(artwork);
                const canvas = master.canvas(dpi);
                const { viewBox, size } = yield* Effect.fromResult(place(canvas, () => Result.map(inkOf(master), (ink) => ink.metrics())));
                const art = yield* UndefinedOr.match(frame.snap, {
                    onUndefined: () => Effect.succeed(nested(master.root, canvas.viewBox)),
                    onDefined: ({ minimum }) =>
                        inkOf(master).pipe(
                            Effect.fromResult,
                            Effect.map((ink) =>
                                nested(
                                    PixelFit.make({ scale: size.width / viewBox.width, origin: Point.of(viewBox.x, viewBox.y), minimum })
                                        .apply(ink)
                                        .toSvg(),
                                    ink.canvas,
                                ),
                            ),
                        ),
                });
                const document = yield* Master.serialize({
                    name: 'svg',
                    attributes: { xmlns: Master.namespace, ...Record.map(size, String), viewBox: viewBox.toViewBox() },
                    children: [
                        ...Array.fromNullishOr(frame.background)
                            .filter(({ alpha }) => alpha !== 0)
                            .map((background) => ({ name: 'rect', attributes: { ...attributesOf(viewBox), style: `fill:${IconTheme.toRgba(background)};stroke:none` }, children: [] })),
                        ...Option.toArray(style).map((sheet) => ({ name: 'style', attributes: {}, children: [sheet] })),
                        art,
                    ],
                });
                return { master, document };
            });
            const open = (master: Master, document: string, options: ParseOptions) =>
                Effect.acquireRelease(Effect.tryPromise({ try: (signal) => parseAsync(document, { ...options, signal }), catch: IconographyError.from({ _tag: 'Render' }, master.subject) }), ({ tree }) => Effect.sync(() => tree.dispose())).pipe(
                    Effect.flatMap((parsed) => Effect.fromResult(complete(parsed, master.subject))),
                );
            const encode = Effect.fnUntraced(function* <A>(icon: IconFamily, rendition: Rendition, write: (tree: usvg.Tree, options: { readonly signal: AbortSignal }) => Promise<A>) {
                const { master, document } = yield* compose(icon, rendition, Option.none());
                const tree = yield* open(master, document, settings(master, rendition.theme, rendition.dpi));
                return yield* Effect.tryPromise({ try: (signal) => write(tree, { signal }), catch: IconographyError.from({ _tag: 'Render' }, master.subject) });
            }, Effect.scoped);
            return {
                png: Effect.fn('Renderer.png')((icon: IconFamily, rendition: Rendition = {}) => Effect.map(encode(icon, rendition, renderPngAsync), bytesOf)),
                bitmap: Effect.fn('Renderer.bitmap')((icon: IconFamily, rendition: Rendition = {}) =>
                    Effect.map(encode(icon, rendition, renderRawAsync), ({ width, height, data }) => Raster.make({ width, height, space: Color.gamuts.sRGB.space, channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }), data: bytesOf(data) })),
                ),
                svg: Effect.fn('Renderer.svg')(function* (icon: IconFamily, rendition: Rendition = {}) {
                    const { theme, dark, dpi } = rendition;
                    const { master, document } = yield* compose(icon, rendition, dark === undefined ? Option.none() : Option.map(Option.fromUndefinedOr(theme), (light) => light.toCss(dark)));
                    const vector = yield* theme === undefined || dark !== undefined
                        ? Effect.succeed(document)
                        : open(master, document, settings(master, theme, dpi)).pipe(Effect.flatMap((tree) => Effect.tryPromise({ try: (signal) => tree.toStringAsync(undefined, signal), catch: IconographyError.from({ _tag: 'Render' }, master.subject) })));
                    return yield* Master.parse(vector, Record.getSomes(Struct.pick(master, ['sourcePath'])));
                }, Effect.scoped),
                ink: Effect.fn('Renderer.ink')((icon: IconFamily, targetWidth?: number) => Effect.fromResult(inkOf(icon.select(targetWidth)))),
                measure: Effect.fn('Renderer.measure')((icon: IconFamily, theme?: IconTheme) =>
                    Effect.fromResult(
                        read(icon.select(), theme, (tree) => {
                            using root = tree.root();
                            return Result.succeed(Option.fromNullOr(nodeExtent({ kind: 'group', value: root })).pipe(Option.map((extent) => Box.make(extent))));
                        }),
                    ),
                ),
            };
        }),
    ),
);

const complete = ({ tree, pendingImages, pendingFonts }: Parsed, subject: string): Result.Result<usvg.Tree, IconographyError> => Array.match([...pendingImages, ...pendingFonts], { onEmpty: () => Result.succeed(tree), onNonEmpty: (names) => Result.fail(IconographyError.of({ _tag: 'Missing', names }, subject)) });

const keyOf = ({ red, green, blue }: usvg.Color): number => (red << 16) | (green << 8) | blue;

const colorOf = (key: number): Color => Color.of(Color.gamuts.sRGB.space, [(key >>> 16) / 0xff, ((key >>> 8) & 0xff) / 0xff, (key & 0xff) / 0xff]);

const attributesOf = (box: Box) => Record.map(Struct.pick(box, Struct.keys(Box.fields)), String);

const nested = (root: Xml.Element, box: Box): Xml.Element => ({ ...root, attributes: { ...root.attributes, ...attributesOf(box), overflow: 'visible' } });

const bytesOf = (view: Uint8Array) => new Uint8Array(view.buffer, view.byteOffset, view.byteLength);

const isPartName = Schema.is(IconTheme.PartName);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Resvg };
