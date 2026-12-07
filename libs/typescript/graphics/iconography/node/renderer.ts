import type { Color } from '@rasm/color/color';
import { Box } from '@rasm/vector/box';
import { Transform } from '@rasm/vector/transform';
import { Array, Cache, Context, Duration, Effect, Exit, Layer, Number, Option, Record, Schema, Stream } from 'effect';
import { Xml } from 'effect/encoding';
import { fontdb, resvg, tiny_skia, usvg } from 'resvg-napi';
import { optimize, type PluginConfig } from 'svgo/browser';
import { Icns } from '#/containers/icns';
import { Ico } from '#/containers/ico';
import { IconographyError } from '#/errors';
import { Frame } from '#/frame';
import { Icon } from '#/icon';
import { Master } from '#/master';
import { Theme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

interface RenderOptions {
    readonly theme?: Theme;
    readonly frame?: Frame;
    readonly dpi?: number;
    readonly optimize?: boolean;
    readonly fontdb?: fontdb.Database;
}
interface RendererConfig {
    readonly fontdb?: fontdb.Database;
    readonly systemFonts?: boolean;
    readonly fontFiles?: readonly string[];
    readonly fontDirs?: readonly string[];
    readonly fontData?: readonly Uint8Array[];
}
interface Viewport {
    readonly viewBox: Box;
    readonly size: Box['size'];
    readonly background: Option.Option<Color>;
    readonly projectFrom?: { readonly master: Master; readonly canvasSize: Box['size'] };
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTRINSIC = Frame.cases.Intrinsic.make({});

// --- [MODELS] --------------------------------------------------------------------------

const decodeDpi = Schema.decodeOption(Schema.Int.check(Schema.isBetween({ minimum: 10, maximum: 4000 })));
const decodePar = Schema.decodeUnknownOption(Transform.PreserveAspectRatio);

// --- [SERVICES] ------------------------------------------------------------------------

const makeRenderer = Effect.fnUntraced(function* (config?: RendererConfig) {
    const defaultFonts = yield* resolveFontDb(config);
    const bboxCache = yield* Cache.makeWith(
        ({ master, theme, fonts }: { readonly master: Master; readonly theme: Option.Option<Theme>; readonly fonts: Option.Option<fontdb.Database> }) =>
            acquireTree(master, Option.getOrUndefined(theme), undefined, Option.getOrUndefined(fonts)).pipe(
                Effect.map((tree) => ({ canvasSize: readTreeSize(tree), inkBounds: readInkBounds(tree) })),
                Effect.scoped,
            ),
        { capacity: 256, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) },
    );
    const withFonts = <O extends { readonly fontdb?: fontdb.Database }>(options?: O) => {
        const fonts = options?.fontdb ?? defaultFonts;
        return fonts === undefined ? options : { ...options, fontdb: fonts };
    };
    const png = (source: Master | Icon, options?: RenderOptions) => renderPng(source, withFonts(options));
    return {
        measure: Effect.fn('Renderer.measure')(function* (source: Master | Icon, theme?: Theme, fonts?: fontdb.Database) {
            return (yield* Cache.get(bboxCache, { master: Icon.resolve(source), theme: Option.fromUndefinedOr(theme), fonts: Option.fromUndefinedOr(fonts ?? defaultFonts) })).inkBounds;
        }),
        svg: (source: Master | Icon, options?: RenderOptions) => renderSvg(source, withFonts(options)),
        adaptiveSvg: Effect.fn('Renderer.adaptiveSvg')(function* (source: Master | Icon, themes: { readonly light: Theme; readonly dark: Theme }, options?: RenderOptions) {
            const { frame, master, subject } = selectMaster(source, options?.frame);
            const measured = frame._tag === 'Intrinsic' ? undefined : yield* Cache.get(bboxCache, { master, theme: Option.none(), fonts: Option.fromUndefinedOr(options?.fontdb ?? defaultFonts) });
            const viewport: Viewport | undefined = measured === undefined ? undefined : { ...Frame.viewport(frame, measured.canvasSize, frame._tag === 'OpticalPad' ? measured.inkBounds : Option.none()), projectFrom: { master, canvasSize: measured.canvasSize } };
            const rewritten = yield* rewriteSvg(master.source, subject, { ...(viewport === undefined ? {} : { viewport }), css: Theme.adaptiveCss(themes) });
            return options?.optimize === true ? yield* optimizeSvg(rewritten, subject, true) : rewritten;
        }),
        png,
        pixels: (source: Master | Icon, options?: RenderOptions & { readonly channels?: 'rgba' | 'argb' }) => renderPixels(source, withFonts(options)),
        ico: Effect.fn('Renderer.ico')(function* (source: Master | Icon, { sizes = [16, 32, 48], frame = (size) => Frame.square(Icon.resolve(source, size), size), ...options }: Omit<RenderOptions, 'frame'> & { readonly sizes?: Array.NonEmptyReadonlyArray<number>; readonly frame?: (size: number) => Frame } = {}) {
            const subject = Master.subject(Icon.resolve(source));
            const pngs = yield* Effect.forEach(Array.dedupe(sizes), (size) => Effect.try({ try: () => frame(size), catch: IconographyError.of({ _tag: 'Unsupported', detail: `invalid ico frame for ${size}px` }, subject) }).pipe(Effect.flatMap((built) => png(source, { ...options, frame: built }))), {
                concurrency: 'unbounded',
            });
            return yield* Ico.encode(pngs, subject);
        }),
        icns: Effect.fn('Renderer.icns')(function* (
            source: Master | Icon,
            {
                types = ['icp4', 'ic11', 'icp5', 'ic12', 'ic07', 'ic13', 'ic08', 'ic14', 'ic09', 'ic10'],
                frame = (size) => Frame.square(Icon.resolve(source, size), size),
                ...options
            }: Omit<RenderOptions, 'frame'> & { readonly types?: Array.NonEmptyReadonlyArray<Icns['entries'][number]['type']>; readonly frame?: (size: number) => Frame } = {},
        ) {
            const subject = Master.subject(Icon.resolve(source));
            const bySize = yield* Cache.make({ capacity: types.length, lookup: (size: number) => Effect.try({ try: () => frame(size), catch: IconographyError.of({ _tag: 'Unsupported', detail: `invalid icns frame for ${size}px` }, subject) }).pipe(Effect.flatMap((built) => png(source, { ...options, frame: built }))) });
            const entries = yield* Effect.forEach(Array.dedupe(types), (type) => Cache.get(bySize, Icns.sizes[type]).pipe(Effect.map((data) => ({ type, png: data }))), { concurrency: 'unbounded' });
            return yield* Icns.make({ entries }).encode(subject);
        }),
    } as const;
});

class Renderer extends Context.Service<Renderer>()('@rasm/iconography/node/renderer', { make: makeRenderer() }) {
    static readonly layer = Layer.effect(Renderer, Renderer.make);
    static readonly layerWith = (config: RendererConfig) => Layer.effect(Renderer, makeRenderer(config));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const loadOwnedFontDb = Effect.fnUntraced(function* (config: RendererConfig) {
    const db = yield* Effect.acquireDisposable(Effect.sync(() => new fontdb.Database()));
    const fail = IconographyError.of({ _tag: 'Render', tool: 'resvg' }, 'fontdb');
    yield* Effect.when(Effect.tryPromise({ try: (signal) => db.loadSystemFontsAsync(signal), catch: fail }), Effect.succeed(config.systemFonts === true));
    yield* Effect.forEach(config.fontDirs ?? [], (dir) => Effect.tryPromise({ try: (signal) => db.loadFontsDirAsync(dir, signal), catch: fail }), { concurrency: 1 });
    yield* Effect.forEach(config.fontFiles ?? [], (file) => Effect.try({ try: () => db.loadFontFile(file), catch: fail }));
    yield* Effect.forEach(config.fontData ?? [], (data) => Effect.try({ try: () => db.loadFontData(data), catch: fail }));
    return db;
});
const resolveFontDb = (config?: RendererConfig) => (config !== undefined && config.fontdb === undefined && (config.systemFonts === true || (config.fontFiles?.length ?? 0) > 0 || (config.fontDirs?.length ?? 0) > 0 || (config.fontData?.length ?? 0) > 0) ? loadOwnedFontDb(config) : Effect.succeed(config?.fontdb));

const selectMaster = (source: Master | Icon, frame: Frame = INTRINSIC) => {
    const master = Icon.resolve(source, Option.getOrUndefined(Frame.targetWidth(frame)));
    return { frame, master, subject: Master.subject(master) };
};

const acquireTree = Effect.fnUntraced(function* (master: Master, theme: Theme | undefined, dpi: number | undefined, fonts: fontdb.Database | undefined) {
    const rawSize = tiny_skia.Size.fromWh(master.size.width, master.size.height);
    const defaultSize = rawSize === null ? undefined : yield* Effect.acquireDisposable(Effect.succeed(rawSize));
    const resourcesDir = Option.getOrUndefined(master.baseDir);
    const styleSheet = theme?.toCss();
    const options: usvg.Options = { ...(dpi === undefined ? {} : { dpi }), ...(resourcesDir === undefined ? {} : { resourcesDir }), ...(styleSheet === undefined ? {} : { styleSheet }), ...(defaultSize === undefined ? {} : { defaultSize }), ...(fonts === undefined ? {} : { fontdb: fonts }) };
    return yield* Effect.acquireDisposable(Effect.tryPromise({ try: (signal) => usvg.Tree.fromStrAsync(master.source, options, signal), catch: IconographyError.of({ _tag: 'Render', tool: 'resvg' }, Master.subject(master)) }));
});

const readTreeSize = (tree: usvg.Tree): Box['size'] => {
    using size = tree.size();
    return { width: size.width(), height: size.height() };
};
const readInkBounds = (tree: usvg.Tree): Option.Option<Box> => {
    using root = tree.root();
    using rect = root.absLayerBoundingBox();
    return rect === null ? Option.none() : Option.some(Box.make({ x: rect.x(), y: rect.y(), width: rect.width(), height: rect.height() }));
};
const clampByte = Number.clamp({ minimum: 0, maximum: 255 });
const fillBackground = (pixmap: tiny_skia.Pixmap, background: Option.Option<Color>) =>
    background.pipe(
        Option.map((bg) => ({ srgb: bg.toGamut({ space: 'srgb' }), alpha: Math.round((bg.alpha ?? 1) * 255) })),
        Option.filter(({ alpha }) => alpha > 0),
        Option.map(({ srgb, alpha }) => {
            const [r, g, b] = srgb.coords.map((channel) => clampByte(Math.round((channel ?? 0) * 255)));
            using color = tiny_skia.Color.fromRgba8(r ?? 0, g ?? 0, b ?? 0, alpha);
            pixmap.fill(color);
            return true;
        }),
    );

const renderSvg = Effect.fn('Renderer.svg')(function* (source: Master | Icon, options?: RenderOptions) {
    const { frame, master, subject } = selectMaster(source, options?.frame);
    const optimizeFlag = options?.optimize === true;
    const passthrough = optimizeFlag ? optimizeSvg(master.source, subject, false) : Effect.succeed(master.source);
    const render = Effect.gen(function* () {
        const tree = yield* acquireTree(master, options?.theme, undefined, options?.fontdb);
        const svg = yield* Effect.tryPromise({ try: (signal) => tree.toStringAsync(undefined, signal), catch: IconographyError.of({ _tag: 'Render', tool: 'resvg' }, subject) });
        const framed = frame._tag === 'Intrinsic' ? svg : yield* rewriteSvg(svg, subject, { viewport: Frame.viewport(frame, readTreeSize(tree), frame._tag === 'OpticalPad' ? readInkBounds(tree) : Option.none()) });
        return optimizeFlag ? yield* optimizeSvg(framed, subject, false) : framed;
    });
    return yield* frame._tag === 'Intrinsic' && options?.theme === undefined ? passthrough : render;
}, Effect.scoped);

const renderPixmap = Effect.fnUntraced(function* (source: Master | Icon, options?: RenderOptions) {
    const { frame, master, subject } = selectMaster(source, options?.frame);
    const dpi = options?.dpi === undefined ? undefined : yield* Effect.fromOption(decodeDpi(options.dpi), IconographyError.of({ _tag: 'Unsupported', detail: `dpi ${options.dpi} must be an integer in 10..4000` }, subject));
    const tree = yield* acquireTree(master, options?.theme, dpi, options?.fontdb);
    const vp = Frame.viewport(frame, readTreeSize(tree), frame._tag === 'OpticalPad' ? readInkBounds(tree) : Option.none());
    const width = Math.max(1, Math.round(vp.size.width));
    const height = Math.max(1, Math.round(vp.size.height));
    const pixmap = yield* Effect.acquireDisposable(Effect.try({ try: () => new tiny_skia.Pixmap(width, height), catch: IconographyError.of({ _tag: 'Render', tool: 'resvg' }, subject) }));
    fillBackground(pixmap, vp.background);
    const transform = Transform.viewport(vp.viewBox, { width, height }, 'none');
    using skiaTransform = tiny_skia.Transform.fromRow(transform.a, transform.b, transform.c, transform.d, transform.e, transform.f);
    yield* Effect.tryPromise({ try: (signal) => resvg.renderAsync(tree, skiaTransform, pixmap, signal), catch: IconographyError.of({ _tag: 'Render', tool: 'resvg' }, subject) });
    return { pixmap, subject } as const;
});

const renderPng = Effect.fn('Renderer.png')(function* (source: Master | Icon, options?: RenderOptions) {
    const { pixmap, subject } = yield* renderPixmap(source, options);
    const buffer = yield* Effect.tryPromise({ try: (signal) => pixmap.encodePngAsync(signal), catch: IconographyError.of({ _tag: 'Render', tool: 'resvg' }, subject) });
    return new Uint8Array(buffer.buffer, buffer.byteOffset, buffer.byteLength);
}, Effect.scoped);

const renderPixels = Effect.fn('Renderer.pixels')(function* (source: Master | Icon, options?: RenderOptions & { readonly channels?: 'rgba' | 'argb' }) {
    const channels = options?.channels ?? 'rgba';
    const { pixmap } = yield* renderPixmap(source, options);
    const [width, height] = [pixmap.width(), pixmap.height()];
    const raw = pixmap.takeDemultiplied();
    const data = new Uint8Array(raw.buffer, raw.byteOffset, raw.byteLength);
    const limit = channels === 'argb' ? data.byteLength : 0;
    for (let i = 0; i < limit; i += 4) {
        const [r, g, b] = [data[i] ?? 0, data[i + 1] ?? 0, data[i + 2] ?? 0];
        data[i] = data[i + 3] ?? 0;
        data[i + 1] = r;
        data[i + 2] = g;
        data[i + 3] = b;
    }
    return { width, height, channels, data } as const;
}, Effect.scoped);

const optimizeSvg = (svg: string, subject: string, preserveStyles: boolean) =>
    Effect.try({
        try: () => optimize(svg, { multipass: true, plugins: [{ name: 'preset-default', params: { overrides: { inlineStyles: false, ...(preserveStyles ? { minifyStyles: false } : {}) } } }, 'removeScripts'] satisfies PluginConfig[] }).data,
        catch: IconographyError.of({ _tag: 'Render', tool: 'svgo' }, subject),
    });

const projectToViewBox = (rect: Box, { master, canvasSize }: NonNullable<Viewport['projectFrom']>, rawPar?: string) => {
    const par = Option.getOrElse(decodePar((rawPar ?? '').trim().replace(/^defer\s+/u, '')), () => 'xMidYMid meet' as const);
    return {
        viewBox: Transform.viewport(master.viewBox, canvasSize, par)
            .inverse()
            .pipe(
                Option.map((inv) => inv.applyBox(rect)),
                Option.getOrElse(() => rect),
            ),
        preserveNone: par === 'none',
    };
};

const buildBackgroundRect = (prefix: string, viewBox: Box, background: Option.Option<Color>): readonly Xml.Element[] =>
    Option.toArray(
        background.pipe(
            Option.filter((bg) => bg.alpha !== 0),
            Option.map((bg) => {
                const srgb = bg.toGamut({ space: 'srgb' });
                return { name: `${prefix}rect`, attributes: { x: String(viewBox.x), y: String(viewBox.y), width: String(viewBox.width), height: String(viewBox.height), style: `fill:${srgb.withAlpha(1).toHex({ collapse: false })};fill-opacity:${srgb.alpha ?? 1};stroke:none` }, children: [] };
            }),
        ),
    );

const rewriteSvg = (svg: string, subject: string, { viewport, css }: { readonly viewport?: Viewport; readonly css?: string }) =>
    Master.parseSvgRoot(svg, subject).pipe(
        Effect.flatMap((root) => {
            const prefix = root.name.slice(0, root.name.indexOf(':') + 1);
            const projected = viewport?.projectFrom === undefined ? { viewBox: viewport?.viewBox, preserveNone: false } : projectToViewBox(viewport.viewBox, viewport.projectFrom, root.attributes['preserveAspectRatio']);
            const base = projected.preserveNone ? root.attributes : Record.filter(root.attributes, (_, key) => key !== 'preserveAspectRatio');
            const attributes = viewport === undefined || projected.viewBox === undefined ? root.attributes : { ...base, width: String(viewport.size.width), height: String(viewport.size.height), viewBox: projected.viewBox.toViewBox() };
            const backgroundNodes = viewport === undefined || projected.viewBox === undefined ? Array.empty<Xml.Element>() : buildBackgroundRect(prefix, projected.viewBox, viewport.background);
            const styleNodes: readonly Xml.Element[] = css === undefined ? [] : [{ name: `${prefix}style`, attributes: {}, children: [css] }];
            return Stream.fromIterable(Xml.toEvents({ name: root.name, attributes, children: [...backgroundNodes, ...root.children, ...styleNodes] })).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.mapError(IconographyError.of({ _tag: 'Unreadable', detail: 'malformed svg' }, subject)));
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer };
