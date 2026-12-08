import { Color } from '@rasm/color/color';
import { Raster } from '@rasm/color/raster';
import { Box } from '@rasm/vector/box';
import { Transform } from '@rasm/vector/transform';
import { Array, Context, Effect, Layer, Match, Option, Path, Predicate, Record, Result, Schema, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { fontdb, tiny_skia, type usvg } from 'resvg-napi';
import { nodeExtent, type Parsed, type ParseOptions, parse, parseAsync, renderPngAsync, renderRawAsync, systemFontsAsync } from 'resvg-napi/helpers';
import { optimize } from 'svgo/browser';
import { Icns } from '#/containers/icns';
import { Ico } from '#/containers/ico';
import { IconographyError } from '#/errors';
import { Frame } from '#/rendition/frame';
import { Theme } from '#/rendition/theme';
import type { Icon } from '#/source/icon';
import { Ink } from '#/source/ink';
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
const BYTE = 8;
const U8_MAX = 2 ** BYTE - 1;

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

// --- [SERVICES] ------------------------------------------------------------------------

const make = Effect.fnUntraced(function* (config: { readonly fonts?: Fonts } = {}) {
    const path = yield* Path.Path;
    const fallback = yield* Option.match(Option.fromUndefinedOr(config.fonts), { onNone: () => Effect.succeed<Inputs['fonts']>([]), onSome: load });
    const extents = new WeakMap<Master, WeakMap<Inputs['fonts'], Map<Theme | undefined, Map<number | undefined, ReturnType<typeof measure>>>>>();
    const inks = new WeakMap<Master, WeakMap<Inputs['fonts'], Result.Result<Ink, IconographyError>>>();
    const fontsOf = (given: Fonts | undefined) => Option.match(Option.fromUndefinedOr(given), { onNone: () => Effect.succeed(fallback), onSome: load });
    const extentsOf = (master: Master, inputs: Inputs) =>
        Effect.suspend(() =>
            Effect.fromResult(
                extents
                    .getOrInsertComputed(master, () => new WeakMap())
                    .getOrInsertComputed(inputs.fonts, () => new Map())
                    .getOrInsertComputed(inputs.theme, () => new Map())
                    .getOrInsertComputed(inputs.dpi, () => measure(master, optionsOf(master, inputs, path))),
            ),
        );
    const inked = (master: Master, fonts: Inputs['fonts']) =>
        Effect.suspend(() => {
            const held = inks.getOrInsertComputed(master, () => new WeakMap());
            return Option.match(Option.fromUndefinedOr(held.get(fonts)), {
                onSome: Effect.fromResult,
                onNone: Effect.fnUntraced(
                    function* () {
                        const { colors } = yield* extentsOf(master, { theme: undefined, fonts, dpi: undefined });
                        const vacant = (key: number): number => (colors.has(key) ? vacant(key + 1) : key);
                        const current = vacant(0);
                        const [, parts] = Array.mapAccum(master.classes.filter(Schema.is(Ink.Paint.cases.Part.fields.name)), current + 1, (from, name) => {
                            const key = vacant(from);
                            return [key + 1, { name, key }] as const;
                        });
                        const roles = new Map<number, typeof Ink.Paint.Type>([[current, Ink.Paint.cases.Current.make({})], ...parts.map(({ name, key }) => [key, Ink.Paint.cases.Part.make({ name })] as const)]);
                        const sentinel = Theme.make({ color: colorOf(current), parts: Record.fromIterableWith(parts, ({ name, key }) => [name, { color: colorOf(key) }]) });
                        const tree = yield* parseTree(master.source, optionsOf(master, { theme: sentinel, fonts, dpi: undefined }, path), Master.subject(master));
                        return yield* Effect.fromResult(
                            Ink.fromTree(
                                tree,
                                master,
                                Match.type<usvg.Paint>().pipe(
                                    Match.discriminator('type')('color', ({ value }) => Option.getOrElse(Option.fromUndefinedOr(roles.get(keyOf(value))), () => Ink.Paint.cases.Fixed.make({ color: colorOf(keyOf(value)) }))),
                                    Match.orElse(({ type }) => Ink.Paint.cases.Server.make({ kind: type })),
                                ),
                            ),
                        );
                    },
                    Effect.result,
                    Effect.tap((result) => Effect.sync(() => held.set(fonts, result))),
                    Effect.flatMap(Effect.fromResult),
                ),
            });
        });
    const rendition = Effect.fnUntraced(function* (icon: Icon, { css, frame = INTRINSIC, fonts: given, dpi }: { readonly css: Option.Option<string>; readonly frame?: Frame; readonly fonts?: Fonts; readonly dpi?: number | undefined }) {
        const master = icon.select(Option.getOrUndefined(Frame.targetWidth(frame)));
        const fonts = yield* fontsOf(given);
        const { canvas } = yield* extentsOf(master, { theme: undefined, fonts, dpi });
        const viewport = yield* Frame.viewport(
            frame,
            canvas,
            Effect.map(inked(master, fonts), (ink) => ink.extent()),
        );
        const document = yield* Stream.fromIterable(
            Xml.toEvents({
                name: 'svg',
                attributes: {
                    ...Option.fromUndefinedOr(master.root.namespace).pipe(
                        Option.map((xmlns) => ({ xmlns })),
                        Option.getOrUndefined,
                    ),
                    ...Record.map(viewport.size, String),
                    viewBox: viewport.viewBox.toViewBox(),
                },
                children: [
                    ...viewport.background.pipe(
                        Option.filter(({ alpha }) => alpha !== 0),
                        Option.map((background) => ({ name: 'rect', attributes: { ...attributesOf(viewport.viewBox), style: `fill:${Theme.paint(background)};stroke:none` }, children: [] })),
                        Option.toArray,
                    ),
                    ...css.pipe(
                        Option.map((sheet) => ({ name: 'style', attributes: {}, children: [sheet] })),
                        Option.toArray,
                    ),
                    { ...master.root, attributes: { ...master.root.attributes, ...attributesOf(canvas.viewBox), overflow: 'visible' } },
                ],
            }),
        ).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.orDie);
        return { master, document, optionsFor: (theme: Theme | undefined) => optionsOf(master, { theme, fonts, dpi }, path) };
    });
    const rasterize = Effect.fnUntraced(function* <A>(icon: Icon, { theme, dpi, ...options }: RenderOptions, encode: (tree: usvg.Tree, signal: AbortSignal) => Promise<A>) {
        const decoded = yield* Option.fromUndefinedOr(dpi).pipe(Option.map(Schema.decodeEffect(Dpi)), Effect.transposeOption);
        const { master, document, optionsFor } = yield* rendition(icon, { ...options, css: Option.none(), dpi: Option.getOrUndefined(decoded) });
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
        svg: Effect.fn('Renderer.svg')(function* (icon: Icon, { theme, optimize: minified = false, ...options }: Omit<RenderOptions, 'theme' | 'dpi'> & { readonly theme?: Theme | typeof Theme.Schemes.Type; readonly optimize?: boolean } = {}) {
            const styling = Match.value(theme).pipe(
                Match.when(Match.undefined, () => ({ paint: Option.none<Theme>(), css: Option.none<string>() })),
                Match.when(isTheme, (painted) => ({ paint: Option.some(painted), css: Option.none<string>() })),
                Match.orElse((schemes) => ({ paint: Option.none<Theme>(), css: Option.some(Theme.adaptiveCss(schemes)) })),
            );
            const { master, document, optionsFor } = yield* rendition(icon, { ...options, css: styling.css });
            const subject = Master.subject(master);
            const vector = yield* Option.match(styling.paint, {
                onNone: () => Effect.succeed(document),
                onSome: (painted) => parseTree(document, optionsFor(painted), subject).pipe(Effect.flatMap((tree) => Effect.tryPromise({ try: (signal) => tree.toStringAsync(undefined, signal), catch: IconographyError.of({ _tag: 'Render' }, subject) }))),
            });
            return minified ? yield* Effect.try({ try: () => optimize(vector, { multipass: true, plugins: [{ name: 'preset-default', params: { overrides: { inlineStyles: false } } }, 'removeScripts'] }).data, catch: IconographyError.of({ _tag: 'Optimize' }, subject) }) : vector;
        }, Effect.scoped),
        png,
        pixels: Effect.fn('Renderer.pixels')(function* (icon: Icon, { order, ...options }: RenderOptions & { readonly order?: typeof Raster.Channels.cases.Straight.Encoded.order } = {}) {
            const decoded = yield* Option.fromUndefinedOr(order).pipe(Option.map(Schema.decodeEffect(Raster.Channels.cases.Straight.fields.order)), Effect.transposeOption);
            const { width, height, data } = yield* rasterize(icon, options, (tree, signal) => renderRawAsync(tree, { signal }));
            const raster = Raster.make({ width, height, space: Color.gamuts.sRGB.space, channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }), data: bytesOf(data) });
            return Option.match(decoded, { onNone: () => raster, onSome: (reordered) => raster.reorder(reordered) });
        }),
        ico: Effect.fn('Renderer.ico')(function* (icon: Icon, { sizes, frame = (size) => Frame.square(icon.select(size), size), ...options }: Omit<RenderOptions, 'frame'> & { readonly sizes: Array.NonEmptyReadonlyArray<number>; readonly frame?: (size: number) => Frame }) {
            const images = yield* Effect.forEach(Array.dedupe(sizes), (size) => png(icon, { ...options, frame: frame(size) }), { concurrency: 'unbounded' });
            return yield* Ico.encode(images, Master.subject(icon.largest));
        }),
        icns: Effect.fn('Renderer.icns')(function* (icon: Icon, { types, frame = (size) => Frame.square(icon.select(size), size), ...options }: Omit<RenderOptions, 'frame'> & { readonly types?: Array.NonEmptyReadonlyArray<keyof typeof Icns.types>; readonly frame?: (size: number) => Frame } = {}) {
            const entries = yield* Effect.forEach(Map.groupBy(Array.dedupe(types ?? Record.keys(Icns.types)), Icns.pixels), ([size, group]) => Effect.map(png(icon, { ...options, frame: frame(size) }), (image) => group.map((type) => Icns.Entry.cases.Image.make({ type, png: image }))), { concurrency: 'unbounded' });
            return yield* Icns.make({ entries: yield* Option.liftPredicate(entries.flat(), Array.isArrayNonEmpty).pipe(Effect.fromOption, Effect.orDie) }).encode(Master.subject(icon.largest));
        }),
        ink: Effect.fn('Renderer.ink')(function* (icon: Icon, { targetWidth, fonts }: { readonly targetWidth?: number; readonly fonts?: Fonts } = {}) {
            return yield* inked(icon.select(targetWidth), yield* fontsOf(fonts));
        }, Effect.scoped),
        audit: Effect.fn('Renderer.audit')(function* <F>(icon: Icon, grid: Checks<F>) {
            const master = icon.select(grid.canvas.width);
            const tree = yield* parseTree(master.source, optionsOf(master, { theme: undefined, fonts: fallback, dpi: undefined }, path), Master.subject(master));
            const toDesign = yield* Transform.viewport(master.viewBox, sizeOf(tree), Option.getOrUndefined(master.preserveAspectRatio)).pipe(
                Option.flatMap((viewport) => viewport.inverse()),
                Effect.fromOption,
                Effect.orDie,
            );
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
    ...master.sourcePath.pipe(
        Option.map((sourcePath) => ({ resourcesDir: path.dirname(sourcePath) })),
        Option.getOrUndefined,
    ),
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
    return Option.fromNullOr(nodeExtent({ kind: 'group', value: root })).pipe(Option.map((extent) => Box.make(extent)));
};

const keyOf = ({ red, green, blue }: usvg.Color): number => (((red << BYTE) | green) << BYTE) | blue;

const colorOf = (key: number): Color => Color.of(Color.gamuts.sRGB.space, [(key >>> (2 * BYTE)) / U8_MAX, ((key >>> BYTE) & U8_MAX) / U8_MAX, (key & U8_MAX) / U8_MAX]);

const solids = (group: usvg.Group): readonly number[] =>
    group.children().flatMap((node) =>
        Match.value(node).pipe(
            Match.discriminatorsExhaustive('kind')({
                group: ({ value }) => solids(value),
                image: () => [],
                path: ({ value }) =>
                    Array.getSomes(
                        [value.fill(), value.stroke()].map((style) =>
                            Option.flatMap(Option.fromNullOr(style), ({ paint }) =>
                                Match.value(paint).pipe(
                                    Match.discriminator('type')('color', ({ value: color }) => keyOf(color)),
                                    Match.option,
                                ),
                            ),
                        ),
                    ),
                text: ({ value }) => solids(value.flattened()),
            }),
        ),
    );

const measure = (master: Master, options: ParseOptions) => {
    const subject = Master.subject(master);
    return Result.try({ try: () => parse(master.source, options), catch: IconographyError.of({ _tag: 'Render' }, subject) }).pipe(
        Result.flatMap((document) => {
            using tree = document.tree;
            using root = tree.root();
            const size = sizeOf(tree);
            return accept(document, subject).pipe(
                Result.flatMap(() =>
                    Transform.viewport(master.viewBox, size, Option.getOrUndefined(master.preserveAspectRatio)).pipe(
                        Option.flatMap((viewport) => viewport.inverse()),
                        Result.fromOption(() => IconographyError.of({ _tag: 'Render' }, subject)()),
                    ),
                ),
                Result.map((design) => ({ canvas: { viewBox: design.applyBox(Box.make({ x: 0, y: 0, ...size })), size }, ink: inkOf(tree), colors: new Set(solids(root)) })),
            );
        }),
    );
};

const attributesOf = (box: Box) => Record.map(Struct.pick(box, Struct.keys(Box.fields)), String);

const bytesOf = (view: Uint8Array) => new Uint8Array(view.buffer, view.byteOffset, view.byteLength);

const endpointsOf = Match.type<tiny_skia.PathSegment>().pipe(
    Match.discriminatorsExhaustive('type')({
        close: () => [],
        moveTo: ({ value }) => [value],
        lineTo: ({ value }) => [value],
        quadTo: ({ value }) => [Array.lastNonEmpty(value)],
        cubicTo: ({ value }) => [Array.lastNonEmpty(value)],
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
