import { basename } from 'node:path';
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
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, FileSystem, Layer, Option, Order, Record, Schema, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { decode } from 'fast-png';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = { symbols: Array.make(50, 1000), ico: Array.make(Array.make(16, 32), Array.make(16, 32, 64, 128, 256)), icns: Array.make(['icp4', 'icp5'] as const, ['icp4', 'icp5', 'ic07', 'ic08', 'ic09', 'ic10'] as const) };
const SYMBOLS_ROOT = fileURLToPath(new URL('outlined/', import.meta.resolve('@material-symbols/svg-400/package.json')));
const RENDER_LAYER = Layer.merge(ResvgRenderer.layer.pipe(Layer.provideMerge(layer)), Digest.layerWebCrypto);

// --- [OPERATIONS] ----------------------------------------------------------------------

const corpus = FileSystem.FileSystem.use((fs) =>
    fs.readDirectory(SYMBOLS_ROOT).pipe(
        Effect.map((files) => {
            const outlined = files.filter((file) => file.endsWith('.svg') && !file.endsWith('-fill.svg')).toSorted(Order.String);
            const count = Array.lastNonEmpty(SIZES.symbols);
            return Array.makeBy(count, (index) => Array.getUnsafe(outlined, Math.floor((index * outlined.length) / count)));
        }),
        Effect.flatMap(
            Effect.forEach(
                Effect.fnUntraced(function* (file) {
                    const source = yield* fs.readFileString(`${SYMBOLS_ROOT}${file}`);
                    return { name: basename(file, '.svg'), master: yield* Master.parse(source.replace('<svg ', '<svg fill="currentColor" ')) };
                }),
            ),
        ),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/iconography', () => {
    it('SVG master optimization', { timeout: 900_000 }, ({ bench }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(RENDER_LAYER);
            const run = Effect.runPromiseWith(context);
            const entries = yield* Effect.provideContext(corpus, context);
            const optimized = yield* Effect.provideContext(
                Effect.forEach(entries, ({ master }) => master.optimize()),
                context,
            );
            const rows = Array.map(SIZES.symbols, (count) => {
                const masters = entries.slice(0, count);
                return [
                    BenchmarkCase.async(bench, `master.optimize ${count} symbols`, {
                        work: () => run(Effect.forEach(masters, ({ master }) => master.optimize())),
                        validate: (output) => {
                            assert.deepStrictEqual(output.map(Struct.get('digest')), optimized.slice(0, count).map(Struct.get('digest')));
                            assert.isTrue(Array.zipWith(output, masters, (result, { master }) => result.viewBox.width > 0 && result.viewBox.height > 0 && result.source.length <= master.source.length).every(Boolean));
                        },
                        fingerprint: (output) => output.map(Struct.get('digest')),
                    }),
                ];
            });
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it('sprite sheet assembly', { timeout: 900_000 }, ({ bench }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(RENDER_LAYER);
            const run = Effect.runPromiseWith(context);
            const entries = yield* Effect.provideContext(corpus, context);
            const rows = Array.map(SIZES.symbols, (count) => {
                const symbols = entries.slice(0, count);
                const masters = Record.fromIterableWith(symbols, ({ name, master }) => [name, master]);
                return [
                    BenchmarkCase.async(bench, `SpriteSheet.build ${count} symbols`, {
                        work: () => run(SpriteSheet.build(masters, { prefix: 'ic-', optimize: true })),
                        validate: (sheet) => {
                            assert.strictEqual(Record.keys(sheet.symbols).length, count);
                            assert.isTrue(symbols.every(({ name }) => sheet.symbols[name]?.id === `ic-${name}` && sheet.svg.includes(`id="ic-${name}"`)));
                        },
                        fingerprint: Struct.get('svg'),
                    }),
                ];
            });
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it('themed measurement and native raster', { timeout: 900_000 }, ({ bench }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(RENDER_LAYER);
            const run = Effect.runPromiseWith(context);
            const [entries, theme] = yield* Effect.provideContext(Effect.all([corpus, Schema.decodeEffect(Theme)({ color: '#1a2b3c' })]), context);
            const frame = Frame.cases.Contain.make({ width: 128, height: 128 });
            const rows = Array.map(SIZES.symbols, (count) => {
                const icons = entries.slice(0, count).map(({ master }) => Icon.of(master));
                return [
                    BenchmarkCase.async(bench, `renderer.measure ${count} symbols`, {
                        work: () => run(Renderer.use((renderer) => Effect.forEach(icons, (icon) => renderer.measure(icon, { theme })))),
                        validate: (bounds) => {
                            assert.strictEqual(bounds.length, count);
                            assert.isTrue(bounds.every(Option.exists(({ width, height }) => width > 0 && height > 0)));
                        },
                        fingerprint: (bounds) => bounds.map(Option.map(({ x, y, width, height }) => [x, y, width, height])),
                    }),
                    BenchmarkCase.async(bench, `renderer.png ${count} symbols`, {
                        work: () => run(Renderer.use((renderer) => Effect.forEach(icons, (icon) => renderer.png(icon, { theme, frame })))),
                        validate: (images) => {
                            const decoded = images.map((bytes) => decode(bytes, { checkCrc: true }));
                            assert.strictEqual(images.length, count);
                            assert.isTrue(decoded.every((png) => png.width === 128 && png.height === 128 && png.depth === 8 && png.channels === 4));
                            assert.isTrue(decoded.every(({ data }) => data.some((channel, index) => index % 4 === 3 && channel > 0) && data.some((channel, index) => index % 4 === 3 && channel === 0) && data.some((channel, index) => index % 4 === 0 && channel > 0)));
                        },
                    }),
                ];
            });
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it('multi-resolution icon containers', { timeout: 900_000 }, ({ bench }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(RENDER_LAYER);
            const run = Effect.runPromiseWith(context);
            const runSync = Effect.runSyncWith(context);
            const icon = Icon.of(Array.headNonEmpty(yield* Effect.provideContext(corpus, context)).master);
            const icoRows = Array.map(SIZES.ico, (sizes) => [
                BenchmarkCase.async(bench, `renderer.ico ${sizes.length} resolutions`, {
                    work: () => run(Renderer.use((renderer) => renderer.ico(icon, { sizes }))),
                    validate: (bytes) =>
                        assert.deepStrictEqual(
                            runSync(Ico.decode(bytes)).map(({ width, height }) => [width, height]),
                            sizes.map((size) => [size, size]),
                        ),
                }),
            ]);
            const icnsRows = Array.map(SIZES.icns, (types: Array.NonEmptyReadonlyArray<keyof typeof Icns.types>) => [
                BenchmarkCase.async(bench, `renderer.icns ${types.length} representations`, {
                    work: () => run(Renderer.use((renderer) => renderer.icns(icon, { types }))),
                    validate: (bytes) => {
                        const { entries } = runSync(Icns.decode(bytes));
                        assert.strictEqual(entries.length, types.length);
                        assert.isTrue(entries.every((entry) => Icns.Entry.guards.Image(entry) && types.includes(entry.type)));
                    },
                }),
            ]);
            yield* Effect.promise(() => Oracle.scale(bench, icoRows));
            yield* Effect.promise(() => Oracle.scale(bench, icnsRows));
        }).pipe(Effect.scoped, Effect.runPromise),
    );
});
