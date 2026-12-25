import { Color } from '@rasm/color/color';
import { Raster } from '@rasm/color/image/raster';
import { AdaptiveColor } from '@rasm/color/theme/adaptive';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Effect, Function, Match, Option, Path, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import type { Xml } from 'effect/encoding';
import { fontdb, type usvg } from 'resvg-napi';
import { nodeExtent, type Parsed, type ParseOptions, parse, parseAsync, type RenderParams, renderPngAsync, renderRawAsync, systemFontsAsync } from 'resvg-napi/helpers';
import { Png } from '#/containers/png';
import { IconographyError } from '#/errors';
import type { IconFamily } from '#/family';
import { Frame } from '#/rendering/frame';
import { Ink } from '#/rendering/ink';
import { inkFromUsvg } from '#/rendering/ink-from-usvg.node';
import { PixelFit } from '#/rendering/pixel-fit';
import { Renderer } from '#/rendering/renderer';
import { IconTheme } from '#/rendering/theme';
import { Master } from '#/source/master';

// --- [TYPES] ---------------------------------------------------------------------------

type Rendition = typeof Renderer.Rendition.Type;
type Fonts = 'system' | readonly (string | Uint8Array | { readonly folder: string })[];

// --- [OPERATIONS] ----------------------------------------------------------------------

const Resvg = Renderer.driver(
    Effect.fnUntraced(function* ({ fonts: sources = [], maxPixels, ...defaults }: Omit<ParseOptions, 'dpi' | 'fontdb' | 'fonts' | 'resourcesDir' | 'styleSheet'> & Pick<RenderParams, 'maxPixels'> & { readonly fonts?: fontdb.Database | Fonts } = {}) {
        const { dirname } = yield* Path.Path;
        const limits = { ...(maxPixels !== undefined && { maxPixels }) };
        const fonts = sources instanceof fontdb.Database ? sources : yield* openFonts(sources);
        const settings = ({ sourcePath }: Master, { theme, mode = 'light', dpi }: Rendition = {}): ParseOptions => ({
            ...defaults,
            fonts,
            ...Record.getSomes({ resourcesDir: Option.map(sourcePath, dirname) }),
            ...UndefinedOr.map(theme, (painted) => ({ styleSheet: painted.toCss(mode) })),
            ...UndefinedOr.map(dpi, (resolution) => ({ dpi: resolution })),
        });
        const read = <A>(master: Master, rendition: Rendition, use: (tree: usvg.Tree) => Result.Result<A, IconographyError>) =>
            Result.try({ try: () => parse(master.source, settings(master, rendition)), catch: IconographyError.from({ _tag: 'Render' }, master.subject) }).pipe(
                Result.flatMap((document) => {
                    using tree = document.tree;
                    return Result.flatMap(complete(document, master.subject), () => use(tree));
                }),
            );
        const inkOf = Function.memoize((master: Master) => {
            const marked = markPaints(master);
            const roles = new Map(marked.map(({ paint, color }) => [color.toHex(), paint]));
            const parts = Record.fromEntries(marked.flatMap(({ paint, color }) => (paint._tag === 'Part' ? [[paint.name, { color: AdaptiveColor.of(color) }] as const] : [])));
            const theme = IconTheme.of(Array.headNonEmpty(marked).color, parts);
            return read(master, { theme }, (tree) =>
                inkFromUsvg(tree, master, ({ red, green, blue }) => {
                    const color = colorOf(red, green, blue);
                    return roles.get(color.toHex()) ?? Ink.Paint.cases.Fixed.make({ color });
                }),
            );
        });
        const compose = Effect.fnUntraced(function* (icon: IconFamily, rendition: Rendition, styles: readonly string[] = []) {
            const { frame = Frame.cases.Intrinsic.make({}), opacity = 1, dpi } = yield* Effect.mapError(decodeRendition(rendition), IconographyError.from({ _tag: 'Attribute', name: 'rendition' }, icon.select().subject));
            const { artwork, place } = Frame.layout(frame);
            const master = icon.select(artwork);
            const canvas = master.canvas(dpi);
            const { viewBox, size } = yield* Effect.fromResult(place(canvas, () => Result.map(inkOf(master), (ink) => ink.metrics())));
            const art = yield* UndefinedOr.match(frame.snap, {
                onUndefined: () => Effect.succeed(nested(master.root, canvas.viewBox)),
                onDefined: ({ minimum }) => {
                    const fit = PixelFit.make({ scale: size.width / viewBox.width, origin: Point.of(viewBox.x, viewBox.y), minimum });
                    return Effect.fromResult(Result.map(inkOf(master), (ink) => nested(fit.apply(ink).toSvg(), ink.canvas)));
                },
            });
            const background = Array.fromNullishOr(frame.background).filter(({ alpha }) => (alpha ?? 0) > 0);
            const drawing: Xml.Element = opacity < 1 ? { name: 'g', attributes: { opacity: `${opacity}` }, children: [art] } : art;
            const document = yield* Master.serialize({
                name: 'svg',
                attributes: { ...Record.map(size, String), viewBox: viewBox.toViewBox() },
                children: [...background.map((color) => ({ name: 'rect', attributes: { ...attributesOf(viewBox), style: `fill:${IconTheme.toRgba(color)};stroke:none` }, children: [] })), ...styles.map((style) => ({ name: 'style', attributes: {}, children: [style] })), drawing],
            });
            return { master, document };
        });
        const draw = Effect.fnUntraced(function* <A>({ master, document }: { readonly master: Master; readonly document: string }, rendition: Rendition, write: (tree: usvg.Tree, options: { readonly signal: AbortSignal }) => Promise<A>) {
            const failed = IconographyError.from({ _tag: 'Render' }, master.subject);
            const parsed = yield* Effect.acquireRelease(Effect.tryPromise({ try: (signal) => parseAsync(document, { ...settings(master, rendition), signal }), catch: failed }), ({ tree }) => Effect.sync(() => tree.dispose()));
            const tree = yield* Effect.fromResult(complete(parsed, master.subject));
            return yield* Effect.tryPromise({ try: (signal) => write(tree, { signal }), catch: failed });
        }, Effect.scoped);
        const encode = <A>(icon: IconFamily, rendition: Rendition, write: (tree: usvg.Tree, options: { readonly signal: AbortSignal }) => Promise<A>) => Effect.flatMap(compose(icon, rendition), (drawing) => draw(drawing, rendition, write));
        return {
            png: Effect.fn('Renderer.png')((icon: IconFamily, rendition: Rendition = {}) =>
                Effect.map(
                    encode(icon, rendition, (tree, options) => renderPngAsync(tree, { ...limits, ...options })),
                    (png) => UndefinedOr.match(rendition.dpi, { onUndefined: () => bytesOf(png), onDefined: (dpi) => Png.atDensity(bytesOf(png), dpi) }),
                ),
            ),
            bitmap: Effect.fn('Renderer.bitmap')((icon: IconFamily, rendition: Rendition = {}) =>
                Effect.map(
                    encode(icon, rendition, (tree, options) => renderRawAsync(tree, { ...limits, ...options })),
                    ({ width, height, data }) => Raster.make({ width, height, space: Color.gamuts.sRGB.space, channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }), data: bytesOf(data) }),
                ),
            ),
            svg: Effect.fn('Renderer.svg')(function* (icon: IconFamily, rendition: Rendition = {}) {
                const { theme, mode } = rendition;
                const live = Array.fromNullishOr(theme).filter(({ isWide, modes }) => isWide || (mode === undefined && modes.length > 1));
                const drawing = yield* compose(
                    icon,
                    rendition,
                    live.map((stated) => stated.toCss(mode)),
                );
                const vector = theme === undefined || live.length > 0 ? drawing.document : yield* draw(drawing, rendition, (tree, { signal }) => tree.toStringAsync(undefined, signal));
                return yield* Effect.fromResult(Master.parse(vector, Struct.pick(drawing.master, ['sourcePath'])));
            }),
            ink: Effect.fn('Renderer.ink')((icon: IconFamily, targetWidth?: number) => Effect.fromResult(inkOf(icon.select(targetWidth)))),
            measure: Effect.fn('Renderer.measure')((icon: IconFamily, rendition: Pick<Rendition, 'theme' | 'mode'> = {}) => {
                const master = icon.select();
                return Effect.fromResult(
                    read(master, rendition, (tree) => {
                        using size = tree.size();
                        using root = tree.root();
                        const design = master.design({ width: size.width(), height: size.height() });
                        return Result.succeed(Option.map(Option.all([design, Option.fromNullOr(nodeExtent({ kind: 'group', value: root }))]), ([matrix, extent]) => Box.make(extent).transform(matrix)));
                    }),
                );
            }),
        };
    }),
);

const openFonts = (fonts: Fonts) =>
    fonts === 'system'
        ? Effect.tryPromise({ try: (signal) => systemFontsAsync(signal), catch: IconographyError.from({ _tag: 'Render' }, 'system fonts') })
        : Effect.acquireDisposable(Effect.sync(() => new fontdb.Database())).pipe(Effect.tap((database) => Effect.forEach(fonts, (font) => loadFont(database, font), { discard: true })));

const loadFont = (database: fontdb.Database, font: Exclude<Fonts, 'system'>[number]) => {
    const missing = IconographyError.from({ _tag: 'Missing', names: [Predicate.isString(font) ? font : 'font data'] }, 'fonts');
    return Match.value(font).pipe(
        Match.when(Predicate.isString, (file) => Effect.try({ try: () => database.loadFontFile(file), catch: missing })),
        Match.when({ folder: Match.string }, ({ folder }) => Effect.tryPromise({ try: (signal) => database.loadFontsDirAsync(folder, signal), catch: missing })),
        Match.orElse((data) => Effect.try({ try: () => database.loadFontData(data), catch: missing })),
    );
};

const complete = ({ tree, pendingImages, pendingFonts }: Parsed, subject: string): Result.Result<usvg.Tree, IconographyError> => Array.match([...pendingImages, ...pendingFonts], { onEmpty: () => Result.succeed(tree), onNonEmpty: (names) => Result.fail(IconographyError.of({ _tag: 'Missing', names }, subject)) });

const colorOf = (red: number, green: number, blue: number): Color => Color.of(Color.gamuts.sRGB.space, [red / 0xff, green / 0xff, blue / 0xff]);

const markPaints = (master: Master) => {
    const held = [Color.black, ...Array.filterMap(master.colors.fixed, Color.parse)];
    const markerOf = (index: number) => colorOf(index % 0x1_00, Math.floor(index / 0x1_00), 0x80);
    const vacant = (index: number): number => (held.some((color) => color.deltaE(markerOf(index), 'OK') < Color.jnd) ? vacant(index + 1) : index);
    const paints = Array.prepend(
        master.classes.filter(isPartName).map((name) => Ink.Paint.cases.Part.make({ name })),
        Ink.Paint.cases.Current.make({}),
    );
    const [, marked] = Array.mapAccum(paints, 0, (from, paint) => {
        const index = vacant(from);
        return [index + 1, { paint, color: markerOf(index) }];
    });
    return marked;
};

const attributesOf = (box: Box) => Record.map(Struct.pick(box, Struct.keys(Box.fields)), String);

const nested = (root: Xml.Element, box: Box): Xml.Element => ({ ...root, attributes: { ...root.attributes, ...attributesOf(box), overflow: 'visible' } });

const bytesOf = (view: Uint8Array) => new Uint8Array(view.buffer, view.byteOffset, view.byteLength);

const isPartName = Schema.is(IconTheme.PartName);
const decodeRendition = Schema.decodeUnknownEffect(Schema.toType(Renderer.Rendition));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Resvg };
