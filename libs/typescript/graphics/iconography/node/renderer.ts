import type { Color } from '@rasm/color/color';
import { Box } from '@rasm/vector/box';
import { Transform } from '@rasm/vector/transform';
import { Array, Boolean, Cache, Context, Duration, Effect, Exit, Function, Layer, Number, Option, Record, Schema, Stream } from 'effect';
import { Xml } from 'effect/encoding';
import { resvg, tiny_skia, usvg } from 'resvg-napi';
import { optimize, type PluginConfig } from 'svgo';
import { IconographyError } from '#/error';
import { Frame } from '#/frame';
import { Icon } from '#/icon';
import type { Master } from '#/master';
import { Theme } from '#/theme';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTRINSIC = Frame.cases.Intrinsic.make({});

// --- [MODELS] --------------------------------------------------------------------------

const decodeDpi = Schema.decodeOption(Schema.Int.check(Schema.isBetween({ minimum: 10, maximum: 4000 })));
const decodePar = Schema.decodeUnknownOption(Transform.PreserveAspectRatio);

// --- [SERVICES] ------------------------------------------------------------------------

class Renderer extends Context.Service<Renderer>()('@rasm/iconography/node/renderer', {
    make: Effect.gen(function* () {
        const bboxCache = yield* Cache.makeWith(({ master, theme }: { readonly master: Master; readonly theme: Option.Option<Theme> }) => acquireTree(master, Option.getOrUndefined(theme), undefined).pipe(Effect.map(readInkBounds), Effect.scoped), {
            capacity: 256,
            timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero),
        });
        return {
            measure: Effect.fn('Renderer.measure')(function* (source: Master | Icon, theme?: Theme) {
                return yield* Cache.get(bboxCache, { master: Icon.resolve(source), theme: Option.fromUndefinedOr(theme) });
            }),
            svg: renderSvg,
            adaptiveSvg: Effect.fn('Renderer.adaptiveSvg')(function* (source: Master | Icon, themes: { readonly light: Theme; readonly dark: Theme }, options?: { readonly frame?: Frame; readonly optimize?: boolean }) {
                const { frame, master, subject } = selectMaster(source, options?.frame);
                const inkBounds = frame._tag === 'OpticalPad' ? yield* Cache.get(bboxCache, { master, theme: Option.none() }) : Option.none();
                const viewport = frame._tag === 'Intrinsic' ? undefined : { ...Frame.viewport(frame, master.size, inkBounds), projectFrom: master };
                const rewritten = yield* rewriteSvg(master.source, subject, { ...(viewport === undefined ? {} : { viewport }), css: Theme.adaptiveCss(themes) });
                return options?.optimize === true ? yield* optimizeSvg(rewritten, subject, true) : rewritten;
            }),
            png: renderPng,
            pixels: renderPixels,
        } as const;
    }),
}) {
    static readonly layer = Layer.effect(Renderer, Renderer.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const subjectOf = (master: Master): string => Option.firstSomeOf([master.sourcePath, master.baseDir]).pipe(Option.getOrElse(() => 'svg'));

const selectMaster = (source: Master | Icon, frame: Frame = INTRINSIC) => {
    const master = Icon.resolve(source, Option.getOrUndefined(Frame.targetWidth(frame)));
    return { frame, master, subject: subjectOf(master) };
};

const acquireTree = (master: Master, theme: Theme | undefined, dpi: number | undefined) => {
    const resourcesDir = Option.getOrUndefined(master.baseDir);
    const styleSheet = theme?.toCss();
    const options: usvg.Options = {
        ...(dpi === undefined ? {} : { dpi }),
        ...(resourcesDir === undefined ? {} : { resourcesDir }),
        ...(styleSheet === undefined ? {} : { styleSheet }),
    };
    return Effect.acquireDisposable(
        Effect.tryPromise({
            try: (signal) => usvg.Tree.fromStrAsync(master.source, options, signal),
            catch: IconographyError.of({ _tag: 'Render', tool: 'resvg' }, subjectOf(master)),
        }),
    );
};

const readTreeSize = (tree: usvg.Tree): typeof Box.Size.Type => {
    using size = tree.size();
    return { width: size.width(), height: size.height() };
};

const readInkBounds = (tree: usvg.Tree): Option.Option<Box> => {
    using root = tree.root();
    using rect = root.absLayerBoundingBox();
    return rect === null ? Option.none() : Option.some(Box.of(rect.x(), rect.y(), rect.width(), rect.height()));
};

const clampByte = Number.clamp({ minimum: 0, maximum: 255 });

const fillBackground = (pixmap: tiny_skia.Pixmap, background: Option.Option<Color>) => {
    Option.match(background, {
        onNone: Function.constVoid,
        onSome: (bg) => {
            const srgb = bg.to('srgb');
            const alpha = Math.round((srgb.alpha ?? 1) * 255);
            Boolean.match(alpha > 0, {
                onFalse: Function.constVoid,
                onTrue: () => {
                    const [r, g, b] = srgb.coords.map((channel) => clampByte(Math.round((channel ?? 0) * 255)));
                    using color = tiny_skia.Color.fromRgba8(r ?? 0, g ?? 0, b ?? 0, alpha);
                    pixmap.fill(color);
                },
            });
        },
    });
};

const renderSvg = Effect.fn('Renderer.svg')(function* (source: Master | Icon, options?: { readonly theme?: Theme; readonly frame?: Frame; readonly optimize?: boolean }) {
    const { frame, master, subject } = selectMaster(source, options?.frame);
    const optimizeFlag = options?.optimize === true;
    return yield* Boolean.match(frame._tag === 'Intrinsic' && options?.theme === undefined, {
        onTrue: () => (optimizeFlag ? optimizeSvg(master.source, subject, false) : Effect.succeed(master.source)),
        onFalse: Effect.fnUntraced(function* () {
            const tree = yield* acquireTree(master, options?.theme, undefined);
            const svg = yield* Effect.tryPromise({
                try: (signal) => tree.toStringAsync(undefined, signal),
                catch: IconographyError.of({ _tag: 'Render', tool: 'resvg' }, subject),
            });
            const framed = frame._tag === 'Intrinsic' ? svg : yield* rewriteSvg(svg, subject, { viewport: Frame.viewport(frame, readTreeSize(tree), frame._tag === 'OpticalPad' ? readInkBounds(tree) : Option.none()) });
            return optimizeFlag ? yield* optimizeSvg(framed, subject, false) : framed;
        }),
    });
}, Effect.scoped);

const renderPixmap = Effect.fnUntraced(function* (source: Master | Icon, options?: { readonly theme?: Theme; readonly frame?: Frame; readonly dpi?: number }) {
    const { frame, master, subject } = selectMaster(source, options?.frame);
    const dpi = options?.dpi === undefined ? undefined : yield* Effect.fromOption(decodeDpi(options.dpi), IconographyError.of({ _tag: 'Unsupported', detail: `dpi ${options.dpi} must be an integer in 10..4000` }, subject));
    const tree = yield* acquireTree(master, options?.theme, dpi);
    const canvasSize = readTreeSize(tree);
    const inkBounds = frame._tag === 'OpticalPad' ? readInkBounds(tree) : Option.none();
    const vp = Frame.viewport(frame, canvasSize, inkBounds);
    const width = Math.max(1, Math.round(vp.size.width));
    const height = Math.max(1, Math.round(vp.size.height));
    const pixmap = yield* Effect.acquireDisposable(
        Effect.try({
            try: () => new tiny_skia.Pixmap(width, height),
            catch: IconographyError.of({ _tag: 'Render', tool: 'resvg' }, subject),
        }),
    );
    fillBackground(pixmap, vp.background);
    const transform = Transform.viewport(vp.viewBox, { width, height }, 'none');
    using skiaTransform = tiny_skia.Transform.fromRow(transform.a, transform.b, transform.c, transform.d, transform.e, transform.f);
    yield* Effect.tryPromise({
        try: (signal) => resvg.renderAsync(tree, skiaTransform, pixmap, signal),
        catch: IconographyError.of({ _tag: 'Render', tool: 'resvg' }, subject),
    });
    return { pixmap, subject } as const;
});

const renderPng = Effect.fn('Renderer.png')(function* (source: Master | Icon, options?: Parameters<typeof renderPixmap>[1]) {
    const { pixmap, subject } = yield* renderPixmap(source, options);
    const buffer = yield* Effect.tryPromise({
        try: (signal) => pixmap.encodePngAsync(signal),
        catch: IconographyError.of({ _tag: 'Render', tool: 'resvg' }, subject),
    });
    return new Uint8Array(buffer);
}, Effect.scoped);

const renderPixels = Effect.fn('Renderer.pixels')(function* (source: Master | Icon, options?: Parameters<typeof renderPixmap>[1] & { readonly channels?: 'rgba' | 'argb' }) {
    const channels = options?.channels ?? 'rgba';
    const { pixmap } = yield* renderPixmap(source, options);
    const width = pixmap.width();
    const height = pixmap.height();
    const rgba = new Uint8Array(pixmap.takeDemultiplied());
    return { width, height, channels, data: channels === 'argb' ? rgbaToArgb(rgba) : rgba } as const;
}, Effect.scoped);

const rgbaToArgb = (rgba: Uint8Array): Uint8Array => {
    const out = new Uint8Array(rgba.byteLength);
    for (let i = 0; i < rgba.byteLength; i += 4) {
        out[i] = rgba[i + 3] ?? 0;
        out[i + 1] = rgba[i] ?? 0;
        out[i + 2] = rgba[i + 1] ?? 0;
        out[i + 3] = rgba[i + 2] ?? 0;
    }
    return out;
};

const optimizeSvg = (svg: string, subject: string, preserveStyles: boolean) => {
    const plugins: PluginConfig[] = [{ name: 'preset-default', params: { overrides: { inlineStyles: false, ...(preserveStyles ? { minifyStyles: false } : {}) } } }];
    return Effect.try({
        try: () => optimize(svg, { multipass: true, plugins }).data,
        catch: IconographyError.of({ _tag: 'Render', tool: 'svgo' }, subject),
    });
};

const projectToViewBox = (rect: Box, master: Master, rawPar?: string) => {
    const cleaned = (rawPar ?? '').trim().replace(/^defer\s+/u, '');
    const par = Option.getOrElse(decodePar(cleaned), () => 'xMidYMid meet' as const);
    const projected = Option.getOrElse(
        Transform.viewport(master.viewBox, master.size, par)
            .inverse()
            .pipe(Option.map((inv) => inv.applyBox(rect))),
        () => rect,
    );
    return { viewBox: projected, preserveNone: par === 'none' };
};

const buildBackgroundRect = (prefix: string, viewBox: Box, background: Option.Option<Color>): readonly Xml.Element[] =>
    Option.filter(background, (bg) => bg.alpha !== 0).pipe(
        Option.match({
            onNone: Array.empty<Xml.Element>,
            onSome: (bg) => {
                const srgb = bg.to('srgb');
                return [
                    {
                        name: `${prefix}rect`,
                        attributes: {
                            x: String(viewBox.x),
                            y: String(viewBox.y),
                            width: String(viewBox.width),
                            height: String(viewBox.height),
                            style: `fill:${srgb.withAlpha(1).toHex({ collapse: false })};fill-opacity:${srgb.alpha ?? 1};stroke:none`,
                        },
                        children: [],
                    },
                ];
            },
        }),
    );

const applyViewport = (attributes: Record.ReadonlyRecord<string, string>, prefix: string, viewport: ReturnType<typeof Frame.viewport> & { readonly projectFrom?: Master }) => {
    const { viewBox, preserveNone } = viewport.projectFrom === undefined ? { viewBox: viewport.viewBox, preserveNone: false } : projectToViewBox(viewport.viewBox, viewport.projectFrom, attributes['preserveAspectRatio']);
    const base = preserveNone ? attributes : Record.filter(attributes, (_, key) => key !== 'preserveAspectRatio');
    return {
        attributes: { ...base, width: String(viewport.size.width), height: String(viewport.size.height), viewBox: viewBox.toViewBox() },
        backgroundNodes: buildBackgroundRect(prefix, viewBox, viewport.background),
    };
};

const rewriteSvg = (
    svg: string,
    subject: string,
    {
        viewport,
        css,
    }: {
        readonly viewport?: Parameters<typeof applyViewport>[2];
        readonly css?: string;
    },
) =>
    Stream.make(svg).pipe(
        Stream.pipeThroughChannel(Xml.decodeString({ namespaces: 'strict' })),
        Stream.pipeThroughChannel(Xml.elements(['{http://www.w3.org/2000/svg}svg'])),
        Stream.runCollect,
        Effect.mapBoth({ onSuccess: Array.head, onFailure: IconographyError.of({ _tag: 'Unreadable', detail: 'malformed svg' }, subject) }),
        Effect.flatMap(Effect.fromOption(IconographyError.of({ _tag: 'Unreadable', detail: 'missing svg root element' }, subject))),
        Effect.flatMap((root) => {
            const prefix = root.name.slice(0, root.name.indexOf(':') + 1);
            const { attributes, backgroundNodes } = viewport === undefined ? { attributes: root.attributes, backgroundNodes: Array.empty<Xml.Element>() } : applyViewport(root.attributes, prefix, viewport);
            const styleNodes: readonly Xml.Element[] = css === undefined ? [] : [{ name: `${prefix}style`, attributes: {}, children: [css] }];
            const updated: Xml.Element = {
                name: root.name,
                attributes,
                children: [...backgroundNodes, ...root.children, ...styleNodes],
            };
            return Stream.fromIterable(Xml.toEvents(updated)).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.mapError(IconographyError.of({ _tag: 'Unreadable', detail: 'malformed svg' }, subject)));
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer };
