import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { Icns } from '@rasm/iconography/containers/icns';
import { Ico } from '@rasm/iconography/containers/ico';
import { Icon } from '@rasm/iconography/icon';
import { Frame } from '@rasm/iconography/rendition/frame';
import { Renderer } from '@rasm/iconography/rendition/renderer';
import { ResvgRenderer } from '@rasm/iconography/rendition/renderer.node';
import { Theme } from '@rasm/iconography/rendition/theme';
import { Master } from '@rasm/iconography/source/master';
import { SpriteSheet } from '@rasm/iconography/sprite/sheet';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { BenchEnvironment } from '@rasm/testing/bench/environment';
import { HeapProfiler } from '@rasm/testing/bench/heap';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Sink } from '@rasm/testing/bench/sink';
import { Array, Cause, Effect, FileSystem, Layer, ManagedRuntime, Option, Record, Schema, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { decode } from 'fast-png';
import { describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SYMBOLS = [
    'home',
    'search',
    'settings',
    'menu',
    'close',
    'add',
    'remove',
    'check',
    'edit',
    'delete',
    'arrow_back',
    'arrow_forward',
    'arrow_upward',
    'arrow_downward',
    'keyboard_arrow_down',
    'keyboard_arrow_up',
    'refresh',
    'undo',
    'redo',
    'check_circle',
    'folder',
    'description',
    'image',
    'download',
    'upload',
    'save',
    'print',
    'share',
    'link',
    'content_copy',
    'visibility',
    'visibility_off',
    'lock',
    'person',
    'group',
    'notifications',
    'star',
    'favorite',
    'info',
    'warning',
    'calendar_month',
    'schedule',
    'language',
    'map',
    'location_on',
    'palette',
    'brush',
    'straighten',
    'architecture',
    'design_services',
];

const SYMBOLS_ROOT = new URL('outlined/', import.meta.resolve('@material-symbols/svg-400/package.json'));
const RENDER_LAYER = Layer.merge(ResvgRenderer.layer.pipe(Layer.provideMerge(layer)), Digest.layerWebCrypto);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readCorpus = Effect.forEach(SYMBOLS, (name) => FileSystem.FileSystem.use((fs) => fs.readFileString(fileURLToPath(new URL(`${name}.svg`, SYMBOLS_ROOT)))).pipe(Effect.map((source) => ({ name, source: source.replace('<svg ', '<svg fill="currentColor" ') }))));

const masters = Effect.flatMap(
    readCorpus,
    Effect.forEach(
        Effect.fnUntraced(function* ({ name, source }) {
            const master = yield* Master.parse(source);
            return { name, master };
        }),
    ),
);

const corpus = Effect.map(
    masters,
    Array.map(({ master }) => Icon.of(master)),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/iconography', () => {
    it('Material Symbols parse and optimization scaling', async ({ bench }) => {
        await using runtime = ManagedRuntime.make(RENDER_LAYER);
        const sources = await runtime.runPromise(readCorpus);
        const optimize = (count: number) => runtime.runPromise(Effect.forEach(sources.slice(0, count), ({ source }) => Master.parse(source).pipe(Effect.flatMap((master) => master.optimize()))));
        const optimized = await optimize(sources.length);
        const parseCases = [10, 50].map((count) =>
            BenchmarkCase.async(bench, `svgo parse + optimize ${count} Material Symbols`, {
                work: () => optimize(count),
                validate: (output) => output.length === count && output.every((master, index) => master.digest === Array.getUnsafe(optimized, index).digest && master.viewBox.width > 0 && master.viewBox.height > 0),
                fingerprint: (output) => output.map(Struct.get('digest')).join(''),
            }),
        );
        const results = await bench.compare(...parseCases);
        Oracle.scale(results, parseCases);
    });

    it('Material Symbols themed measurement and native raster', { timeout: 300_000 }, async ({ bench }) => {
        await using runtime = ManagedRuntime.make(RENDER_LAYER);
        const [icons, theme] = await runtime.runPromise(Effect.all([corpus, Schema.decodeEffect(Theme)({ color: '#1a2b3c' })]));
        const rasterCases = [24, 128, 512].map((size) =>
            BenchmarkCase.async(bench, `resvg.measure + png 50 symbols at ${size}px`, {
                work: () =>
                    runtime.runPromise(
                        Renderer.use((renderer) =>
                            Effect.forEach(
                                icons,
                                Effect.fnUntraced(function* (icon) {
                                    const bounds = yield* renderer.measure(icon, { theme });
                                    const bytes = yield* renderer.png(icon, { theme, frame: Frame.cases.Contain.make({ width: size, height: size }) });
                                    return { bounds, bytes };
                                }),
                            ),
                        ),
                    ),
                validate: (images) =>
                    images.length === icons.length &&
                    images.every(({ bytes }) => {
                        const png = decode(bytes, { checkCrc: true });
                        return (
                            png.width === size && png.height === size && png.depth === 8 && png.channels === 4 && png.data.some((channel, index) => index % 4 === 3 && channel > 0) && png.data.some((channel, index) => index % 4 === 3 && channel === 0) && png.data.some((channel, index) => index % 4 === 0 && channel > 0)
                        );
                    }) &&
                    images.every(({ bounds }) => Option.isSome(bounds)),
                fingerprint: (images) => images.map(({ bounds, bytes }) => [Option.map(bounds, ({ x, y, width, height }) => [x, y, width, height]), bytes]),
            }),
        );
        const results = await bench.compare(...rasterCases);
        Oracle.scale(results, rasterCases);
        const nativeRun = Effect.tryPromise({
            try: (signal) =>
                runtime.runPromise(
                    Renderer.use((renderer) => Effect.forEach([...icons, ...icons], (icon) => renderer.png(icon, { theme, frame: Frame.cases.Contain.make({ width: 128, height: 128 }) }), { discard: true })),
                    { signal },
                ),
            catch: (cause) => new Cause.UnknownError(cause, 'native icon leak check'),
        });
        await Effect.runPromise(
            BenchEnvironment.measureAllocations()
                ? HeapProfiler.measure({ before: Effect.void, run: nativeRun, after: Effect.void, clear: Effect.sync(Sink.clear) }, 2 * icons.length).pipe(
                      Effect.tap(({ externalAndArrayBufferBytes }) => Effect.sync(() => Oracle.verify('resvg native retained memory across 100 renders', externalAndArrayBufferBytes <= 0, `${externalAndArrayBufferBytes} retained bytes`))),
                  )
                : Effect.void,
        );
    });

    it('optimized sprites and multi-resolution icon containers', async ({ bench }) => {
        await using runtime = ManagedRuntime.make(RENDER_LAYER);
        const entries = await runtime.runPromise(masters);
        const icon = Icon.of(Array.getUnsafe(entries, 0).master);
        const icoSizes = Array.make(16, 32, 64, 128, 256);
        const icnsTypes: Array.NonEmptyReadonlyArray<keyof typeof Icns.types> = ['icp4', 'icp5', 'ic07', 'ic08', 'ic09', 'ic10'];
        const spriteCases = [10, 50].map((count) =>
            BenchmarkCase.async(bench, `sprite-sheet.build ${count} symbols`, {
                work: () =>
                    runtime.runPromise(
                        SpriteSheet.build(
                            Record.fromIterableWith(entries.slice(0, count), ({ name, master }) => [name, master]),
                            { prefix: 'ic-', optimize: true },
                        ),
                    ),
                validate: (sheet) => Record.keys(sheet.symbols).length === count && entries.slice(0, count).every(({ name }) => sheet.symbols[name]?.id === `ic-${name}` && sheet.svg.includes(`id="ic-${name}"`)),
                fingerprint: (sheet) => sheet.svg,
            }),
        );
        const results = await bench.compare(
            ...spriteCases,
            BenchmarkCase.async(bench, 'ICO render + pack + decode 5 resolutions', {
                work: () => runtime.runPromise(Renderer.use((renderer) => renderer.ico(icon, { sizes: icoSizes })).pipe(Effect.flatMap(Ico.decode))),
                validate: (output) => output.length === icoSizes.length && output.every(({ width, height }, index) => width === Array.getUnsafe(icoSizes, index) && height === width),
                fingerprint: (output) => output.map(Struct.get('png')),
            }),
            BenchmarkCase.async(bench, 'ICNS render + pack + decode 6 representations', {
                work: () => runtime.runPromise(Renderer.use((renderer) => renderer.icns(icon, { types: icnsTypes })).pipe(Effect.flatMap(Icns.decode))),
                validate: (output) => output.entries.length === icnsTypes.length && output.entries.every((entry) => Icns.Entry.guards.Image(entry) && icnsTypes.includes(entry.type)),
                fingerprint: (output) => output.entries.filter(Icns.Entry.guards.Image).map(({ png }) => png),
            }),
        );
        Oracle.scale(results, spriteCases);
    });
});
