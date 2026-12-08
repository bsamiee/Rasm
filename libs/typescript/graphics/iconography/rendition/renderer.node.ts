import { Box } from '@rasm/vector/box';
import { Transform } from '@rasm/vector/transform';
import { spaces } from 'colorjs.io/fn';
import { Array, Context, Effect, Layer, Match, Option, Path, Predicate, Record, Result, Schema, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { fontdb, tiny_skia, type usvg } from 'resvg-napi';
import { nodeExtent, type Parsed, type ParseOptions, parse, parseAsync, renderPngAsync, renderRawAsync, systemFontsAsync } from 'resvg-napi/helpers';
import { optimize } from 'svgo/browser';
import { Icns } from '#/containers/icns';
import { Ico } from '#/containers/ico';
import { IconographyError } from '#/errors';
import { Frame } from '#/rendition/frame';
import { Raster } from '#/rendition/raster';
import { Theme } from '#/rendition/theme';
import type { Icon } from '#/source/icon';
import { Master } from '#/source/master';

// --- [TYPES] ---------------------------------------------------------------------------

type Fonts = typeof Fonts.Type;
type Inputs = { readonly theme: Theme | undefined; readonly fonts: NonNullable<ParseOptions['fonts']>; readonly dpi: number | undefined };
type RenderOptions = { readonly theme?: Theme; readonly frame?: Frame; readonly dpi?: number; readonly fonts?: Fonts };
type Checks<F> = {
    readonly canvas: Box['size'];
    readonly checkCanvas: (viewBox: Box) => readonly F[];
    readonly checkInk: (ink: Box) => readonly F[];
    readonly checkStroke: (stroke: { readonly width: number; readonly caps: usvg.LineCap; readonly joins: usvg.LineJoin; readonly centerline: readonly number[] }) => readonly F[];
    readonly checkPaint: (node: { readonly filled: boolean; readonly text: boolean }) => readonly F[];
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTRINSIC = Frame.cases.Intrinsic.make({});

// --- [MODELS] --------------------------------------------------------------------------

const Dpi = Schema.Finite.check(Schema.isGreaterThan(0));
const Paths = Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([])));
const Fonts = Schema.Union([
    Schema.TaggedStruct('System', {}),
    Schema.TaggedStruct('Sources', { files: Paths, directories: Paths, data: Schema.Array(Schema.Uint8Array).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))) }).check(
        Schema.makeFilter(({ files, directories, data }) => Array.isReadonlyArrayNonEmpty([...files, ...directories, ...data]), { expected: 'a font file, directory, or buffer' }),
    ),
    Schema.TaggedStruct('Database', { database: Schema.instanceOf(fontdb.Database) }),
]).pipe(Schema.toTaggedUnion('_tag'));
const isTheme = Schema.is(Theme);
const decodeAlignment = Schema.decodeUnknownOption(Transform.PreserveAspectRatio);

// --- [SERVICES] ------------------------------------------------------------------------

const make = Effect.fnUntraced(function* (config: { readonly fonts?: Fonts } = {}) {
    const path = yield* Path.Path;
    const fallback = yield* Option.match(Option.fromUndefinedOr(config.fonts), { onNone: () => Effect.succeed<Inputs['fonts']>([]), onSome: load });
    const extents = new WeakMap<Master, WeakMap<Inputs['fonts'], Map<Theme | undefined, Map<number | undefined, ReturnType<typeof measure>>>>>();
    const fontsOf = (given: Fonts | undefined) => Option.match(Option.fromUndefinedOr(given), { onNone: () => Effect.succeed(fallback), onSome: load });
    const extentsOf = (master: Master, inputs: Inputs) =>
        Effect.suspend(() =>
            Effect.fromResult(
                extents
                    .getOrInsertComputed(master, () => new WeakMap())
                    .getOrInsertComputed(inputs.fonts, () => new Map())
                    .getOrInsertComputed(inputs.theme, () => new Map())
                    .getOrInsertComputed(inputs.dpi, () => measure(master.source, optionsOf(master, inputs, path), Master.subject(master))),
            ),
        );
    const rendition = Effect.fnUntraced(function* (icon: Icon, { themes, css, frame = INTRINSIC, fonts: given, dpi }: { readonly themes: Array.NonEmptyReadonlyArray<Theme | undefined>; readonly css: Option.Option<string>; readonly frame?: Frame; readonly fonts?: Fonts; readonly dpi?: number | undefined }) {
        const master = icon.select(Option.getOrUndefined(Frame.targetWidth(frame)));
        const fonts = yield* fontsOf(given);
        const measured = yield* Effect.forEach(themes, (theme) => extentsOf(master, { theme, fonts, dpi }));
        const { canvas } = Array.headNonEmpty(measured);
        const document = yield* frameMaster(master, { canvas, viewport: Frame.viewport(frame, canvas, Box.unionAll(Array.getSomes(measured.map(Struct.get('ink'))))), css });
        return { master, document, optionsFor: (theme: Theme | undefined) => optionsOf(master, { theme, fonts, dpi }, path) };
    });
    const rasterize = Effect.fnUntraced(function* <A>(icon: Icon, { theme, dpi, ...options }: RenderOptions, encode: (tree: usvg.Tree, signal: AbortSignal) => Promise<A>) {
        const decoded = yield* Effect.transposeOption(Option.map(Option.fromUndefinedOr(dpi), Schema.decodeEffect(Dpi)));
        const { master, document, optionsFor } = yield* rendition(icon, { ...options, themes: [theme], css: Option.none(), dpi: Option.getOrUndefined(decoded) });
        const tree = yield* parseTree(document, optionsFor(theme), Master.subject(master));
        return yield* Effect.tryPromise({ try: (signal) => encode(tree, signal), catch: IconographyError.of({ _tag: 'Render' }, Master.subject(master)) });
    }, Effect.scoped);
    const png = Effect.fn('Renderer.png')(function* (icon: Icon, options: RenderOptions = {}) {
        return bytesOf(yield* rasterize(icon, options, (tree, signal) => renderPngAsync(tree, { signal })));
    });
    return {
        measure: Effect.fn('Renderer.measure')(function* (icon: Icon, { theme, fonts: given }: Pick<RenderOptions, 'theme' | 'fonts'> = {}) {
            const fonts = yield* fontsOf(given);
            const { ink } = yield* extentsOf(icon.select(), { theme, fonts, dpi: undefined });
            return ink;
        }, Effect.scoped),
        svg: Effect.fn('Renderer.svg')(function* (icon: Icon, { theme, optimize: minified = false, ...options }: Omit<RenderOptions, 'theme' | 'dpi'> & { readonly theme?: Theme | Parameters<typeof Theme.adaptiveCss>[0]; readonly optimize?: boolean } = {}) {
            const styling = Match.value(theme).pipe(
                Match.when(Match.undefined, () => ({ themes: Array.of(undefined), paint: Option.none<Theme>(), css: Option.none<string>() })),
                Match.when(isTheme, (painted) => ({ themes: Array.of(painted), paint: Option.some(painted), css: Option.none<string>() })),
                Match.orElse((schemes) => ({ themes: Array.make(schemes.light, schemes.dark), paint: Option.none<Theme>(), css: Option.some(Theme.adaptiveCss(schemes)) })),
            );
            const { master, document, optionsFor } = yield* rendition(icon, { ...options, themes: styling.themes, css: styling.css });
            const vector = yield* Option.match(styling.paint, { onNone: () => Effect.succeed(document), onSome: (painted) => paintTree(document, optionsFor(painted), Master.subject(master)) });
            return minified ? yield* minify(vector, Master.subject(master)) : vector;
        }, Effect.scoped),
        png,
        pixels: Effect.fn('Renderer.pixels')(function* (icon: Icon, { order, ...options }: RenderOptions & { readonly order?: typeof Raster.Encoded.order } = {}) {
            const decoded = yield* Effect.transposeOption(Option.map(Option.fromUndefinedOr(order), Schema.decodeEffect(Raster.fields.order)));
            const { width, height, data } = yield* rasterize(icon, options, (tree, signal) => renderRawAsync(tree, { signal }));
            const raster = Raster.fromImageData({ width, height, data: bytesOf(data) });
            return Option.match(decoded, { onNone: () => raster, onSome: (reordered) => raster.reorder(reordered) });
        }),
        ico: Effect.fn('Renderer.ico')(function* (icon: Icon, { sizes, frame = (size) => Frame.square(icon.select(size), size), ...options }: Omit<RenderOptions, 'frame'> & { readonly sizes: Array.NonEmptyReadonlyArray<number>; readonly frame?: (size: number) => Frame }) {
            const images = yield* Effect.forEach(Array.dedupe(sizes), (size) => png(icon, { ...options, frame: frame(size) }), { concurrency: 'unbounded' });
            return yield* Ico.encode(images, Master.subject(icon.largest));
        }),
        icns: Effect.fn('Renderer.icns')(function* (icon: Icon, { types, frame = (size) => Frame.square(icon.select(size), size), ...options }: Omit<RenderOptions, 'frame'> & { readonly types?: Array.NonEmptyReadonlyArray<Icns['entries'][number]['type']>; readonly frame?: (size: number) => Frame } = {}) {
            const entries = yield* Effect.forEach(
                Map.groupBy(Array.dedupe(types ?? Record.keys(Icns.sizes)), (type) => Icns.sizes[type]),
                ([size, group]) => Effect.map(png(icon, { ...options, frame: frame(size) }), (image) => group.map((type) => ({ type, png: image }))),
                { concurrency: 'unbounded' },
            );
            const icns = yield* Effect.orDie(Schema.decodeUnknownEffect(Icns)({ entries: entries.flat() }));
            return yield* icns.encode(Master.subject(icon.largest));
        }),
        audit: Effect.fn('Renderer.audit')(function* <F>(icon: Icon, grid: Checks<F>) {
            const master = icon.select(grid.canvas.width);
            const subject = Master.subject(master);
            const [tree, root] = yield* Effect.all([parseTree(master.source, optionsOf(master, { theme: undefined, fonts: fallback, dpi: undefined }, path), subject), Master.parseSvgRoot(master.source, subject)]);
            const alignment = Option.getOrUndefined(Option.flatMap(Xml.attribute(root, '', 'preserveAspectRatio'), decodeAlignment));
            const toDesign = yield* Effect.orDie(Effect.fromOption(Option.flatMap(Transform.viewport(master.viewBox, sizeOf(tree), alignment), (viewport) => viewport.inverse())));
            using design = tiny_skia.Transform.fromRow(toDesign.a, toDesign.b, toDesign.c, toDesign.d, toDesign.e, toDesign.f);
            return [...grid.checkCanvas(master.viewBox), ...Option.match(inkOf(tree), { onNone: () => [], onSome: (ink) => grid.checkInk(toDesign.applyBox(ink)) }), ...auditGroup(tree.root(), design, grid)];
        }, Effect.scoped),
    } as const;
});

class Renderer extends Context.Service<Renderer>()('@rasm/iconography/rendition/renderer.node/Renderer', { make: make() }) {
    static readonly Fonts = Fonts;
    static readonly layer = Layer.effect(Renderer, Renderer.make);
    static readonly layerWith = (config: { readonly fonts?: Fonts }) => Layer.effect(Renderer, make(config));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const load = Fonts.match({
    System: ({ _tag }) => Effect.tryPromise({ try: (signal) => systemFontsAsync(signal), catch: IconographyError.of({ _tag: 'Render' }, _tag) }),
    Sources: ({ _tag, files, directories, data }) =>
        Effect.acquireDisposable(Effect.sync(() => new fontdb.Database())).pipe(
            Effect.tap((database) => Effect.forEach(directories, (directory) => Effect.tryPromise({ try: (signal) => database.loadFontsDirAsync(directory, signal), catch: IconographyError.of({ _tag: 'Render' }, _tag) }), { discard: true })),
            Effect.tap((database) => Effect.forEach(files, (file) => Effect.try({ try: () => database.loadFontFile(file), catch: IconographyError.of({ _tag: 'Missing', names: [file] }, _tag) }), { discard: true })),
            Effect.tap((database) => Effect.forEach(data, (buffer) => Effect.sync(() => database.loadFontData(buffer)), { discard: true })),
        ),
    Database: ({ database }) => Effect.succeed(database),
});

const optionsOf = (master: Master, { theme, fonts, dpi }: Inputs, path: Path.Path): ParseOptions => ({
    fonts,
    ...Option.getOrUndefined(Option.map(master.sourcePath, (sourcePath) => ({ resourcesDir: path.dirname(sourcePath) }))),
    ...(theme === undefined ? {} : { styleSheet: theme.toCss() }),
    ...(dpi === undefined ? {} : { dpi }),
});

const accept = ({ tree, pendingImages, pendingFonts }: Parsed, subject: string): Result.Result<usvg.Tree, IconographyError> => Array.match([...pendingImages, ...pendingFonts], { onEmpty: () => Result.succeed(tree), onNonEmpty: (names) => Result.fail(IconographyError.of({ _tag: 'Missing', names }, subject)()) });

const parseTree = (source: string, options: ParseOptions, subject: string) =>
    Effect.acquireRelease(Effect.tryPromise({ try: (signal) => parseAsync(source, { ...options, signal }), catch: IconographyError.of({ _tag: 'Render' }, subject) }), ({ tree }) => Effect.sync(() => tree.dispose())).pipe(Effect.flatMap((document) => Effect.fromResult(accept(document, subject))));

const sizeOf = (tree: usvg.Tree): Box['size'] => {
    using size = tree.size();
    return { width: size.width(), height: size.height() };
};

const inkOf = (tree: usvg.Tree): Option.Option<Box> => {
    using root = tree.root();
    return Option.map(Option.fromNullOr(nodeExtent({ kind: 'group', value: root })), (extent) => Box.make(extent));
};

const measure = (source: string, options: ParseOptions, subject: string) =>
    Result.try({ try: () => parse(source, options), catch: IconographyError.of({ _tag: 'Render' }, subject) }).pipe(
        Result.flatMap((document) => {
            using tree = document.tree;
            return Result.map(accept(document, subject), () => ({ canvas: sizeOf(tree), ink: inkOf(tree) }));
        }),
    );

const attributesOf = (box: Box) => Record.map(Struct.pick(box, Struct.keys(Box.fields)), String);

const frameMaster = (master: Master, { canvas, viewport, css }: { readonly canvas: Box['size']; readonly viewport: ReturnType<typeof Frame.viewport>; readonly css: Option.Option<string> }) =>
    Master.parseSvgRoot(master.source, Master.subject(master)).pipe(
        Effect.flatMap((root) =>
            Stream.fromIterable(
                Xml.toEvents({
                    name: 'svg',
                    attributes: { ...Option.getOrUndefined(Option.map(Option.fromUndefinedOr(root.namespace), (xmlns) => ({ xmlns }))), ...Record.map(viewport.size, String), viewBox: viewport.viewBox.toViewBox() },
                    children: [
                        ...Option.toArray(
                            Option.map(
                                Option.filter(viewport.background, ({ alpha }) => alpha !== 0),
                                (background) => ({ name: 'rect', attributes: { ...attributesOf(viewport.viewBox), style: `fill:${background.to(spaces.sRGB).toCss({ format: 'rgba_number', inGamut: true })};stroke:none` }, children: [] }),
                            ),
                        ),
                        ...Option.toArray(Option.map(css, (sheet) => ({ name: 'style', attributes: {}, children: [sheet] }))),
                        { ...root, attributes: { ...root.attributes, ...attributesOf(Box.make({ x: 0, y: 0, ...canvas })), overflow: 'visible' } },
                    ],
                }),
            ).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.orDie),
        ),
    );

const paintTree = (document: string, options: ParseOptions, subject: string) => parseTree(document, options, subject).pipe(Effect.flatMap((tree) => Effect.tryPromise({ try: (signal) => tree.toStringAsync(undefined, signal), catch: IconographyError.of({ _tag: 'Render' }, subject) })));

const minify = (svg: string, subject: string) => Effect.try({ try: () => optimize(svg, { multipass: true, plugins: [{ name: 'preset-default', params: { overrides: { inlineStyles: false } } }, 'removeScripts'] }).data, catch: IconographyError.of({ _tag: 'Optimize' }, subject) });

const bytesOf = (view: Uint8Array) => new Uint8Array(view.buffer, view.byteOffset, view.byteLength);

const endpointsOf = Match.type<tiny_skia.PathSegment>().pipe(
    Match.discriminatorsExhaustive('type')({
        close: () => [],
        moveTo: ({ value }) => [value],
        lineTo: ({ value }) => [value],
        quadTo: ({ value: [, to] }) => [to],
        cubicTo: ({ value: [, , to] }) => [to],
    }),
);

const auditGroup = <F>(group: usvg.Group, design: tiny_skia.Transform, grid: Checks<F>): readonly F[] =>
    group.children().flatMap((node) =>
        Match.value(node).pipe(
            Match.discriminatorsExhaustive('kind')({
                group: ({ value }) => auditGroup(value, design, grid),
                image: () => [],
                path: ({ value }) => {
                    const placed = value.absTransform().postConcat(design);
                    const [scaleX, scaleY] = placed.getScale();
                    return [
                        ...Option.match(Option.fromNullOr(value.stroke()), {
                            onNone: () => [],
                            onSome: (stroke) => grid.checkStroke({ width: stroke.width * Math.sqrt(scaleX * scaleY), caps: stroke.linecap, joins: stroke.linejoin, centerline: placed.mapPoints(value.data().flatMap(endpointsOf)).flatMap(({ x, y }) => [x, y]) }),
                        }),
                        ...grid.checkPaint({ filled: Predicate.isNotNull(value.fill()), text: false }),
                    ];
                },
                text: ({ value }) => grid.checkPaint({ filled: value.chunks().some(({ spans }) => spans.some(({ fill }) => Predicate.isNotNull(fill))), text: true }),
            }),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer };
