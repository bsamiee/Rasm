import { spawn } from '@rasm/process/spawn';
import { formatHex } from 'culori';
import { Cache, Context, Duration, Effect, Exit, Filter, Function, Layer, Option, Schema, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { ChildProcessSpawner } from 'effect/process';
import sharp from 'sharp';
import { type CustomPlugin, optimize, type PluginConfig } from 'svgo';
import { IconographyError } from '#/error';
import { Frame } from '#/frame';
import { Icon } from '#/icon';
import type { Master } from '#/master';
import { Palette } from '#/palette';

// --- [TYPES] ---------------------------------------------------------------------------

interface RenderKey {
    readonly master: Master;
    readonly palette: Option.Option<Palette>;
    readonly dpi: Option.Option<number>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CACHE_OPTIONS = { capacity: 256, timeToLive: <A, E>(exit: Exit.Exit<A, E>) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) } as const;
const INTRINSIC = Frame.cases.Intrinsic.make({});
const ALIGN_RATIO: Readonly<Record<string, number>> = { Min: 0, Mid: 0.5, Max: 1 };
const PAR_PATTERN = /^(?:defer\s+)?(?:(?<none>none)|x(?<x>Min|Mid|Max)Y(?<y>Min|Mid|Max))(?:\s+(?<meetOrSlice>meet|slice))?$/u;

// --- [MODELS] --------------------------------------------------------------------------

const isIntrinsic = Frame.isAnyOf(['Intrinsic']);
const isOpticalPad = Frame.isAnyOf(['OpticalPad']);
const decodeDpi = Schema.decodeOption(Schema.Int.check(Schema.isBetween({ minimum: 10, maximum: 4000 })));
const decodeSvgSize = Schema.decodeUnknownOption(Schema.Struct(Struct.Record(['width', 'height'], Schema.FiniteFromString.check(Schema.isGreaterThan(0)))));
const decodeBounds = Schema.decodeUnknownEffect(Schema.TemplateLiteralParser([Schema.Finite, ',', Schema.Finite, ',', Schema.Finite, ',', Schema.Finite]));

// --- [SERVICES] ------------------------------------------------------------------------

class Renderer extends Context.Service<Renderer>()('@rasm/iconography/renderer', {
    make: Effect.gen(function* () {
        const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
        const execBytes = runTool(spawner, Stream.mkUint8Array);
        const execText = runTool(spawner, readText);
        const themedCache = yield* Cache.makeWith(
            Effect.fnUntraced(function* ({ master, palette, dpi }: RenderKey) {
                const styled = Option.isSome(palette) ? yield* rewriteSvg(master.source, subjectOf(master), { css: palette.value.toCss() }) : master.source;
                const svg = yield* execText('usvg', master, dpi, ['-', '-c'], styled);
                const attributes = yield* Stream.make(svg).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.filterMap(Filter.tagged('StartElement')), Stream.map(Struct.get('attributes')), Stream.runHead, Effect.orDie);
                return { svg, size: Option.getOrElse(Option.flatMap(attributes, decodeSvgSize), Function.constant(master.size)) };
            }),
            CACHE_OPTIONS,
        );
        const bboxCache = yield* Cache.makeWith(
            Effect.fnUntraced(function* (key: RenderKey) {
                const { master, palette, dpi } = key;
                const svg = Option.isSome(palette) ? (yield* Cache.get(themedCache, key)).svg : master.source;
                const output = yield* execText('resvg', master, dpi, ['--query-bbox', '-'], svg).pipe(Effect.catchIf(isEmptySvgError, Function.constant(Effect.undefined)));
                if (output === undefined) {
                    return { x: 0, y: 0, width: 0, height: 0 } as const;
                }
                const [x, , y, , width, , height] = yield* decodeBounds(output.trim()).pipe(Effect.mapError(IconographyError.of({ _tag: 'Unreadable', detail: 'bounding box' }, subjectOf(master))));
                return { x, y, width, height } as const;
            }),
            CACHE_OPTIONS,
        );
        const prepareVector = Effect.fnUntraced(function* (master: Master, frame: typeof Frame.Type, palette: Option.Option<Palette>, dpi: Option.Option<number>, optimizeFlag: boolean) {
            const plugins: readonly PluginConfig[] = optimizeFlag ? [{ name: 'preset-default', params: { overrides: { inlineStyles: false } } }] : [];
            const key = { master, palette, dpi };
            if (isIntrinsic(frame)) {
                const svg = Option.isSome(palette) ? (yield* Cache.get(themedCache, key)).svg : master.source;
                return optimizeFlag ? yield* rewriteSvg(svg, subjectOf(master), { plugins }) : svg;
            }
            const base = yield* Cache.get(themedCache, key);
            const inkBounds = isOpticalPad(frame) ? yield* Cache.get(bboxCache, key) : undefined;
            return yield* rewriteSvg(base.svg, subjectOf(master), { viewport: Frame.viewport(frame, base.size, inkBounds), plugins });
        });
        const renderPng = Effect.fnUntraced(function* (source: Master | Icon, options?: { readonly palette?: Palette; readonly frame?: typeof Frame.Type; readonly dpi?: number }) {
            const { frame, master, subject } = selectMaster(source, options?.frame);
            const dpi = options?.dpi === undefined ? Option.none<number>() : Option.some(yield* Effect.fromOption(decodeDpi(options.dpi), IconographyError.of({ _tag: 'Unsupported', detail: `dpi ${options.dpi} must be an integer in 10..4000` }, subject)));
            const svg = yield* prepareVector(master, frame, Option.fromUndefinedOr(options?.palette), dpi, false);
            const bytes = yield* execBytes('resvg', master, dpi, ['-', '-c'], svg);
            return { subject, bytes };
        });
        return {
            measure: Effect.fn('Renderer.measure')(function* (source: Master | Icon, palette?: Palette) {
                return yield* Cache.get(bboxCache, { master: Icon.resolve(source), palette: Option.fromUndefinedOr(palette), dpi: Option.none() });
            }),
            svg: Effect.fn('Renderer.svg')(function* (source: Master | Icon, options?: { readonly palette?: Palette; readonly frame?: typeof Frame.Type; readonly optimize?: boolean }) {
                const { frame, master } = selectMaster(source, options?.frame);
                return yield* prepareVector(master, frame, Option.fromUndefinedOr(options?.palette), Option.none(), options?.optimize === true);
            }),
            adaptiveSvg: Effect.fn('Renderer.adaptiveSvg')(function* (source: Master | Icon, themes: { readonly light: Palette; readonly dark: Palette }, options?: { readonly frame?: typeof Frame.Type; readonly optimize?: boolean }) {
                const { frame, master, subject } = selectMaster(source, options?.frame);
                const inkBounds = isOpticalPad(frame) ? yield* Cache.get(bboxCache, { master, palette: Option.none(), dpi: Option.none() }) : undefined;
                const viewport = isIntrinsic(frame) ? undefined : { ...Frame.viewport(frame, master.size, inkBounds), projectFrom: master };
                const plugins: readonly PluginConfig[] = options?.optimize === true ? [{ name: 'preset-default', params: { overrides: { inlineStyles: false, minifyStyles: false } } }] : [];
                return yield* rewriteSvg(master.source, subject, { ...(viewport === undefined ? {} : { viewport }), css: Palette.adaptiveCss(themes), plugins });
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
                } = yield* Effect.tryPromise({
                    try: () => {
                        const pipeline = sharp(bytes).toColorspace('srgb').ensureAlpha();
                        return (
                            channels === 'argb'
                                ? pipeline.recomb([
                                      [0, 0, 0, 1],
                                      [1, 0, 0, 0],
                                      [0, 1, 0, 0],
                                      [0, 0, 1, 0],
                                  ])
                                : pipeline
                        )
                            .raw()
                            .toBuffer({ resolveWithObject: true });
                    },
                    catch: IconographyError.of({ _tag: 'Render', tool: 'sharp' }, subject),
                });
                return { width, height, channels, data: new Uint8Array(data) } as const;
            }),
        } as const;
    }),
}) {
    static readonly layer = Layer.effect(Renderer, Renderer.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isEmptySvgError = (error: IconographyError) => Error.isError(error.cause) && error.cause.message.includes('SVG has no content');

const subjectOf = (master: Master) => Option.getOrElse(master.baseDir, () => 'svg');

const selectMaster = (source: Master | Icon, frame: typeof Frame.Type = INTRINSIC) => {
    const master = Icon.resolve(source, Option.getOrUndefined(Frame.targetWidth(frame)));
    return { frame, master, subject: subjectOf(master) };
};

const readText = <E>(stream: Stream.Stream<Uint8Array, E>) => stream.pipe(Stream.decodeText(), Stream.mkString);

const runTool = <A>(spawner: ChildProcessSpawner.ChildProcessSpawner['Service'], readStdout: <E>(stream: Stream.Stream<Uint8Array, E>) => Effect.Effect<A, E>) =>
    Effect.fnUntraced(function* (tool: 'usvg' | 'resvg', master: Master, dpi: Option.Option<number>, args: readonly string[], input: string) {
        const fail = IconographyError.of({ _tag: 'Render', tool }, subjectOf(master));
        const argv = [tool, '--quiet', ...Option.match(dpi, { onNone: () => [], onSome: (value) => ['--dpi', String(value)] }), ...Option.match(master.baseDir, { onNone: () => [], onSome: (dir) => ['--resources-dir', dir] }), ...args] as const;
        const handle = yield* spawn(argv, { stdin: Stream.make(input).pipe(Stream.encodeText), detached: false }).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner), Effect.mapError(fail));
        const [stdout, stderr, code] = yield* Effect.all([readStdout(handle.stdout), readText(handle.stderr), handle.exitCode], { concurrency: 'unbounded' }).pipe(Effect.mapError(fail));
        if (code !== 0) {
            const detail = stderr.trim();
            return yield* fail(detail.length > 0 ? new Error(detail) : undefined);
        }
        return stdout;
    }, Effect.scoped);

const rewriteSvg = (
    svg: string,
    subject: string,
    {
        viewport,
        css,
        plugins = [],
    }: {
        readonly viewport?: ReturnType<typeof Frame.viewport> & { readonly projectFrom?: Master };
        readonly css?: string;
        readonly plugins?: readonly PluginConfig[];
    },
) =>
    Effect.try({
        try: () => {
            if (viewport === undefined && css === undefined) {
                return optimize(svg, { multipass: true, plugins: [...plugins] }).data;
            }
            const state = { matched: false };
            const plugin: CustomPlugin = {
                name: 'rewriteSvg',
                fn: (_root, _params, info) => {
                    if (info.multipassCount > 0) {
                        return null;
                    }
                    return {
                        element: {
                            exit: (node, parentNode) => {
                                if (parentNode.type !== 'root' || (node.name !== 'svg' && !node.name.endsWith(':svg'))) {
                                    return;
                                }
                                state.matched = true;
                                const prefix = node.name.slice(0, node.name.indexOf(':') + 1);
                                if (viewport !== undefined) {
                                    const { viewBox, preserveNone } = viewport.projectFrom === undefined ? { viewBox: viewport.viewBox, preserveNone: false } : projectToViewBox(viewport.viewBox, viewport.projectFrom, node.attributes['preserveAspectRatio']);
                                    Object.assign(node.attributes, {
                                        width: String(viewport.size.width),
                                        height: String(viewport.size.height),
                                        viewBox: `${viewBox.x} ${viewBox.y} ${viewBox.width} ${viewBox.height}`,
                                    });
                                    if (!preserveNone) {
                                        Reflect.deleteProperty(node.attributes, 'preserveAspectRatio');
                                    }
                                    if (Option.isSome(viewport.background) && viewport.background.value.alpha !== 0) {
                                        node.children.unshift({
                                            type: 'element',
                                            name: `${prefix}rect`,
                                            attributes: {
                                                x: String(viewBox.x),
                                                y: String(viewBox.y),
                                                width: String(viewBox.width),
                                                height: String(viewBox.height),
                                                style: `fill:${formatHex(viewport.background.value)};fill-opacity:${viewport.background.value.alpha ?? 1};stroke:none`,
                                            },
                                            children: [],
                                        });
                                    }
                                }
                                if (css !== undefined) {
                                    node.children.push({ type: 'element', name: `${prefix}style`, attributes: {}, children: [{ type: 'text', value: css }] });
                                }
                            },
                        },
                    };
                },
            };
            const { data } = optimize(svg, { multipass: plugins.length > 0, plugins: [plugin, ...plugins] });
            if (!state.matched) {
                throw new Error('missing svg root element');
            }
            return data;
        },
        catch: IconographyError.of(plugins.length > 0 ? { _tag: 'Render', tool: 'svgo' } : { _tag: 'Unreadable', detail: 'malformed svg' }, subject),
    });

const projectToViewBox = (rect: Master['viewBox'], { size, viewBox }: Master, rawPar?: string) => {
    const groups = PAR_PATTERN.exec((rawPar ?? '').trim())?.groups;
    const scaleX = size.width / viewBox.width;
    const scaleY = size.height / viewBox.height;
    const preserveNone = groups?.['none'] !== undefined;
    const scale = groups?.['meetOrSlice'] === 'slice' ? Math.max(scaleX, scaleY) : Math.min(scaleX, scaleY);
    const sx = preserveNone ? scaleX : scale;
    const sy = preserveNone ? scaleY : scale;
    const offsetX = preserveNone ? 0 : (size.width - viewBox.width * scale) * (ALIGN_RATIO[groups?.['x'] ?? ''] ?? 0.5);
    const offsetY = preserveNone ? 0 : (size.height - viewBox.height * scale) * (ALIGN_RATIO[groups?.['y'] ?? ''] ?? 0.5);
    return {
        preserveNone,
        viewBox: {
            x: viewBox.x + (rect.x - offsetX) / sx,
            y: viewBox.y + (rect.y - offsetY) / sy,
            width: rect.width / sx,
            height: rect.height / sy,
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer };
