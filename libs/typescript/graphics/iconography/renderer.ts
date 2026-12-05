import { spawn } from '@rasm/process/spawn';
import { formatHex } from 'culori';
import { Cache, Context, Data, Duration, Effect, Exit, Function, Layer, Option, Record, Schema, Stream } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import sharp, { type Matrix4x4 } from 'sharp';
import { type CustomPlugin, optimize, type PluginConfig, type XastElement } from 'svgo';
import { IconographyError } from '#/error';
import { Frame } from '#/frame';
import { Icon } from '#/icon';
import type { Master } from '#/master';
import { Palette } from '#/palette';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CACHE_CAPACITY = 256;
const INTRINSIC = Frame.cases.Intrinsic.make({});
const ZERO_BOUNDS = { x: 0, y: 0, width: 0, height: 0 } as const;
const ALIGN_RATIO: Readonly<Record<string, number>> = { Min: 0, Mid: 0.5, Max: 1 };
const PAR_PATTERN = /^(?:defer\s+)?(?<align>none|x(?:Min|Mid|Max)Y(?:Min|Mid|Max))(?:\s+(?<meetOrSlice>meet|slice))?$/u;
const ARGB_MATRIX: Matrix4x4 = [
    [0, 0, 0, 1],
    [1, 0, 0, 0],
    [0, 1, 0, 0],
    [0, 0, 1, 0],
];

// --- [MODELS] --------------------------------------------------------------------------

const Dpi = Schema.Int.check(Schema.isBetween({ minimum: 10, maximum: 4000 }));
const decodeDpi = Schema.decodeUnknownOption(Dpi);
const Bounds = Schema.TemplateLiteralParser([Schema.Finite, ',', Schema.Finite, ',', Schema.Finite, ',', Schema.Finite]);

class RenderKey extends Data.Class<{
    readonly master: Master;
    readonly palette: Option.Option<Palette>;
    readonly dpi: Option.Option<number>;
}> {}

// --- [SERVICES] ------------------------------------------------------------------------

class Renderer extends Context.Service<Renderer>()('@rasm/iconography/renderer', {
    make: Effect.gen(function* () {
        const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
        const execBytes = runTool(spawner, Stream.mkUint8Array);
        const execText = runTool(spawner, (stdout) => stdout.pipe(Stream.decodeText(), Stream.mkString));
        const themedCache = yield* Cache.makeWith(
            Effect.fnUntraced(function* ({ master, palette, dpi }: RenderKey) {
                const subject = subjectOf(master);
                const styled = Option.isSome(palette) ? yield* transformRoot(master.source, 'injectStyle', injectStyle(palette.value.toCss()), subject) : master.source;
                const svg = yield* execText('usvg', [...dpiArgs(dpi), ...resourcesArgs(master), '-', '-c'], styled, subject);
                return { svg, size: readSvgSize(svg, master.size) };
            }),
            { capacity: CACHE_CAPACITY, timeToLive: cacheTtl },
        );
        const bboxCache = yield* Cache.makeWith(
            Effect.fnUntraced(function* (key: RenderKey) {
                const { master, palette, dpi } = key;
                const subject = subjectOf(master);
                const svg = Option.isSome(palette) ? (yield* Cache.get(themedCache, key)).svg : master.source;
                const output = yield* execText('resvg', ['--query-bbox', ...dpiArgs(dpi), ...resourcesArgs(master), '-'], svg, subject).pipe(Effect.catchIf(isEmptySvgError, Function.constant(Effect.undefined)));
                if (output === undefined) {
                    return ZERO_BOUNDS;
                }
                const [x, , y, , width, , height] = yield* Schema.decodeUnknownEffect(Bounds)(output.trim()).pipe(Effect.mapError(IconographyError.of({ _tag: 'Unreadable', detail: 'bounding box' }, subject)));
                return { x, y, width, height } as const;
            }),
            { capacity: CACHE_CAPACITY, timeToLive: cacheTtl },
        );
        const prepareVector = Effect.fnUntraced(function* (source: Master | Icon, options?: { readonly palette?: Palette; readonly frame?: typeof Frame.Type; readonly dpi?: Option.Option<number>; readonly optimize?: boolean }) {
            const frame = options?.frame ?? INTRINSIC;
            const master = Icon.resolve(source, Option.getOrUndefined(Frame.targetWidth(frame)));
            const subject = subjectOf(master);
            const palette = Option.fromUndefinedOr(options?.palette);
            const dpi = options?.dpi ?? Option.none<number>();
            const optimizeFlag = options?.optimize === true;
            const extraPlugins: readonly PluginConfig[] = optimizeFlag ? [{ name: 'preset-default', params: { overrides: { inlineStyles: false } } }] : [];
            const key = new RenderKey({ master, palette, dpi });
            const base = Option.isSome(palette) || !Frame.guards.Intrinsic(frame) ? yield* Cache.get(themedCache, key) : { svg: master.source, size: master.size };
            if (Frame.guards.Intrinsic(frame)) {
                return { master, svg: optimizeFlag ? yield* optimizeSvg(base.svg, extraPlugins, subject) : base.svg };
            }
            const inkBounds = Frame.guards.OpticalPad(frame) ? yield* Cache.get(bboxCache, key) : undefined;
            const geometry = Frame.viewport(frame, base.size, inkBounds);
            return {
                master,
                svg: yield* transformRoot(base.svg, 'applyViewport', applyViewport(geometry), subject, extraPlugins),
            };
        });
        const renderPng = Effect.fnUntraced(function* (source: Master | Icon, options?: { readonly palette?: Palette; readonly frame?: typeof Frame.Type; readonly dpi?: number }) {
            const frame = options?.frame ?? INTRINSIC;
            const subject = subjectOf(Icon.resolve(source, Option.getOrUndefined(Frame.targetWidth(frame))));
            const dpi = yield* parseDpi(options?.dpi, subject);
            const { master, svg } = yield* prepareVector(source, { ...options, frame, dpi });
            const bytes = yield* execBytes('resvg', [...dpiArgs(dpi), ...resourcesArgs(master), '-', '-c'], svg, subject);
            return { subject, bytes };
        });
        return {
            measure: Effect.fn('Renderer.measure')(function* (source: Master | Icon, palette?: Palette) {
                return yield* Cache.get(bboxCache, new RenderKey({ master: Icon.resolve(source), palette: Option.fromUndefinedOr(palette), dpi: Option.none() }));
            }),
            svg: Effect.fn('Renderer.svg')(function* (source: Master | Icon, options?: { readonly palette?: Palette; readonly frame?: typeof Frame.Type; readonly optimize?: boolean }) {
                return (yield* prepareVector(source, options)).svg;
            }),
            adaptiveSvg: Effect.fn('Renderer.adaptiveSvg')(function* (source: Master | Icon, themes: { readonly light: Palette; readonly dark: Palette }, options?: { readonly frame?: typeof Frame.Type; readonly optimize?: boolean }) {
                const frame = options?.frame ?? INTRINSIC;
                const master = Icon.resolve(source, Option.getOrUndefined(Frame.targetWidth(frame)));
                const subject = subjectOf(master);
                const inkBounds = Frame.guards.OpticalPad(frame) ? yield* Cache.get(bboxCache, new RenderKey({ master, palette: Option.none(), dpi: Option.none() })) : undefined;
                const geometry = Frame.guards.Intrinsic(frame) ? undefined : Frame.viewport(frame, master.size, inkBounds);
                const css = Palette.adaptiveCss(themes);
                const extraPlugins: readonly PluginConfig[] = options?.optimize === true ? [{ name: 'preset-default', params: { overrides: { inlineStyles: false, minifyStyles: false } } }] : [];
                return yield* transformRoot(master.source, 'adaptiveSvg', applyAdaptive(master, geometry, css), subject, extraPlugins);
            }),
            png: Effect.fn('Renderer.png')(function* (source: Master | Icon, options?: { readonly palette?: Palette; readonly frame?: typeof Frame.Type; readonly dpi?: number }) {
                return (yield* renderPng(source, options)).bytes;
            }),
            pixels: Effect.fn('Renderer.pixels')(function* (source: Master | Icon, options?: { readonly palette?: Palette; readonly frame?: typeof Frame.Type; readonly channels?: 'rgba' | 'argb'; readonly dpi?: number }) {
                const { subject, bytes } = yield* renderPng(source, options);
                const channels = options?.channels ?? 'rgba';
                const {
                    data,
                    info: { width, height },
                } = yield* decodePixels(bytes, channels, subject);
                return { width, height, channels, data: new Uint8Array(data) } as const;
            }),
        } as const;
    }),
}) {
    static readonly layer = Layer.effect(Renderer, Renderer.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const cacheTtl = <A, E>(exit: Exit.Exit<A, E>) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero);

const isEmptySvgError = (error: IconographyError) => Error.isError(error.cause) && error.cause.message.includes('SVG has no content');

const injectStyle = (css: string) => (root: XastElement, prefix: string) => appendStyle(root, prefix, css);

const applyViewport = (geometry: ReturnType<typeof Frame.viewport>) => (root: XastElement, prefix: string) => applyGeometry(root, prefix, geometry);

const subjectOf = (master: Master) => Option.getOrElse(master.baseDir, () => 'svg');

const resourcesArgs = (master: Master): readonly string[] => Option.match(master.baseDir, { onNone: () => [], onSome: (dir) => ['--resources-dir', dir] });

const dpiArgs = (dpi: Option.Option<number>): readonly string[] => Option.match(dpi, { onNone: () => [], onSome: (value) => ['--dpi', String(value)] });

const parseDpi = (dpi: number | undefined, subject: string) => {
    if (dpi === undefined) {
        return Effect.succeedNone;
    }
    return Effect.fromOption(decodeDpi(dpi), () => IconographyError.of({ _tag: 'Unsupported', detail: `dpi ${dpi} must be an integer in 10..4000` }, subject)()).pipe(Effect.asSome);
};

const runTool = <A>(spawner: ChildProcessSpawner.ChildProcessSpawner['Service'], readStdout: <E>(stream: Stream.Stream<Uint8Array, E>) => Effect.Effect<A, E>) =>
    Effect.fnUntraced(function* (tool: 'usvg' | 'resvg', args: readonly string[], input: string, subject: string) {
        const fail = IconographyError.of({ _tag: 'Render', tool }, subject);
        const handle = yield* spawn([tool, '--quiet', ...args], { stdin: Stream.make(input).pipe(Stream.encodeText), detached: false }).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner), Effect.mapError(fail));
        const [stdout, stderr, code] = yield* Effect.all([readStdout(handle.stdout), handle.stderr.pipe(Stream.decodeText(), Stream.mkString), handle.exitCode], { concurrency: 'unbounded' }).pipe(Effect.mapError(fail));
        if (code !== 0) {
            const detail = stderr.trim();
            return yield* fail(detail.length > 0 ? new Error(detail) : undefined);
        }
        return stdout;
    }, Effect.scoped);

const decodePixels = (bytes: Uint8Array, channels: 'rgba' | 'argb', subject: string) =>
    Effect.tryPromise({
        try: () => {
            const pipeline = sharp(bytes).toColorspace('srgb').ensureAlpha();
            return (channels === 'argb' ? pipeline.recomb(ARGB_MATRIX) : pipeline).raw().toBuffer({ resolveWithObject: true });
        },
        catch: IconographyError.of({ _tag: 'Render', tool: 'sharp' }, subject),
    });

const svgRootPlugin = (name: string, visit: (root: XastElement, prefix: string) => void): CustomPlugin => ({
    name,
    fn: (_root, _params, info) =>
        info.multipassCount > 0
            ? null
            : {
                  element: {
                      exit: (node, parentNode) => {
                          if (parentNode.type !== 'root' || (node.name !== 'svg' && !node.name.endsWith(':svg'))) {
                              return;
                          }
                          const colon = node.name.indexOf(':');
                          visit(node, colon === -1 ? '' : node.name.slice(0, colon + 1));
                      },
                  },
              },
});

const readSvgSize = (svg: string, fallback: Master['size']): Master['size'] => {
    const state: { size: Master['size'] } = { size: fallback };
    optimize(svg, {
        plugins: [
            svgRootPlugin('readSvgSize', (root) => {
                const width = Number(root.attributes['width']);
                const height = Number(root.attributes['height']);
                if (Number.isFinite(width) && Number.isFinite(height) && width > 0 && height > 0) {
                    state.size = { width, height };
                }
            }),
        ],
    });
    return state.size;
};

const transformRoot = (svg: string, name: string, mutate: (root: XastElement, prefix: string) => void, subject: string, extraPlugins: readonly PluginConfig[] = []) =>
    Effect.try({
        try: () => {
            const state = { matched: false };
            const plugin = svgRootPlugin(name, (root, prefix) => {
                state.matched = true;
                mutate(root, prefix);
            });
            const { data } = optimize(svg, { multipass: extraPlugins.length > 0, plugins: [plugin, ...extraPlugins] });
            if (!state.matched) {
                throw new Error('missing svg root element');
            }
            return data;
        },
        catch: IconographyError.of(extraPlugins.length > 0 ? { _tag: 'Render', tool: 'svgo' } : { _tag: 'Unreadable', detail: 'malformed svg' }, subject),
    });

const appendStyle = (root: XastElement, prefix: string, css: string) => {
    root.children.push({ type: 'element', name: `${prefix}style`, attributes: {}, children: [{ type: 'text', value: css }] });
};

const applyAdaptive = (master: Master, geometry: ReturnType<typeof Frame.viewport> | undefined, css: string) => (root: XastElement, prefix: string) => {
    if (geometry !== undefined) {
        const { viewBox, preserveNone } = projectToViewBox(geometry.viewBox, master, root.attributes['preserveAspectRatio']);
        applyGeometry(root, prefix, { ...geometry, viewBox }, preserveNone);
    }
    appendStyle(root, prefix, css);
};

const applyGeometry = (root: XastElement, prefix: string, { viewBox, size, background }: ReturnType<typeof Frame.viewport>, preserveNone = false) => {
    Object.assign(root.attributes, {
        width: String(size.width),
        height: String(size.height),
        viewBox: `${viewBox.x} ${viewBox.y} ${viewBox.width} ${viewBox.height}`,
    });
    if (!preserveNone) {
        Reflect.deleteProperty(root.attributes, 'preserveAspectRatio');
    }
    if (Option.isSome(background) && background.value.alpha !== 0) {
        root.children.unshift({
            type: 'element',
            name: `${prefix}rect`,
            attributes: {
                x: String(viewBox.x),
                y: String(viewBox.y),
                width: String(viewBox.width),
                height: String(viewBox.height),
                style: `fill:${formatHex(background.value)};fill-opacity:${background.value.alpha ?? 1};stroke:none`,
            },
            children: [],
        });
    }
};

const optimizeSvg = (svg: string, plugins: readonly PluginConfig[], subject: string) =>
    Effect.try({
        try: () => optimize(svg, { multipass: true, plugins: [...plugins] }).data,
        catch: IconographyError.of({ _tag: 'Render', tool: 'svgo' }, subject),
    });

const projectToViewBox = (rect: Master['viewBox'], master: Master, rawPar?: string) => {
    const groups = PAR_PATTERN.exec((rawPar ?? '').trim())?.groups;
    const align = groups?.['align'] ?? 'xMidYMid';
    if (align === 'none') {
        const scaleX = master.size.width / master.viewBox.width;
        const scaleY = master.size.height / master.viewBox.height;
        return {
            preserveNone: true,
            viewBox: {
                x: master.viewBox.x + rect.x / scaleX,
                y: master.viewBox.y + rect.y / scaleY,
                width: rect.width / scaleX,
                height: rect.height / scaleY,
            },
        };
    }
    const scale = groups?.['meetOrSlice'] === 'slice' ? Math.max(master.size.width / master.viewBox.width, master.size.height / master.viewBox.height) : Math.min(master.size.width / master.viewBox.width, master.size.height / master.viewBox.height);
    const alignX = Option.getOrElse(Record.get(ALIGN_RATIO, align.slice(1, 4)), () => 0.5);
    const alignY = Option.getOrElse(Record.get(ALIGN_RATIO, align.slice(5)), () => 0.5);
    const offsetX = (master.size.width - master.viewBox.width * scale) * alignX;
    const offsetY = (master.size.height - master.viewBox.height * scale) * alignY;
    return {
        preserveNone: false,
        viewBox: {
            x: master.viewBox.x + (rect.x - offsetX) / scale,
            y: master.viewBox.y + (rect.y - offsetY) / scale,
            width: rect.width / scale,
            height: rect.height / scale,
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer };
