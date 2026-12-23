import { basename } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { Icon } from '@rasm/iconography/icon';
import { Frame } from '@rasm/iconography/rendition/frame';
import { Renderer } from '@rasm/iconography/rendition/renderer';
import { ResvgRenderer } from '@rasm/iconography/rendition/renderer.node';
import { Theme } from '@rasm/iconography/rendition/theme';
import { Master } from '@rasm/iconography/source/master';
import { SpriteSheet } from '@rasm/iconography/sprite/sheet';
import { Path } from '@rasm/vector/path';
import { Region } from '@rasm/vector/region';
import { Array, Effect, FileSystem, Layer, Number, Option, Order, Record, Schema, Stream, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Xml } from 'effect/encoding';
import { decode } from 'fast-png';
import { assert, describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const SYMBOLS_ROOT = fileURLToPath(new URL('outlined/', import.meta.resolve('@material-symbols/svg-400/package.json')));
const OUTLINE = /\bd="(?<data>[^"]+)"/v;
const PAINT = { color: '#1a2b3c', channels: [0x1a, 0x2b, 0x3c, 0xff] };
const FRAME = Frame.cases.Contain.make({ width: 96, height: 96 });
const APPLE_ICON_PIXELS = { ic07: 128, ic08: 256, ic09: 512, ic10: 1024 } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const coverage = ({ source, viewBox }: Master) => Region.of(Option.fromUndefinedOr(OUTLINE.exec(source)?.groups?.['data']).pipe(Option.getOrThrow, Schema.decodeSync(Path.Svg))).area() / (viewBox.width * viewBox.height);
const paths = (element: Xml.Element) => Master.descendants(element).flatMap(({ name, attributes }) => (name === 'path' ? [attributes['d']] : []));

// --- [FIXTURES] ------------------------------------------------------------------------

const RENDER_LAYER = Layer.merge(ResvgRenderer.layer.pipe(Layer.provideMerge(layer)), Digest.layerWebCrypto);

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/iconography', () => {
    it('symbol set optimization, sprite sheets, and icon images', { timeout: 900_000 }, ({ bench }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(RENDER_LAYER);
            const run = Effect.runPromiseWith(context);
            const runSync = Effect.runSyncWith(context);
            const fs = yield* Effect.provideContext(FileSystem.FileSystem, context);
            const files = (yield* fs.readDirectory(SYMBOLS_ROOT)).filter((file) => file.endsWith('.svg') && !file.endsWith('-fill.svg')).toSorted(Order.String);
            const theme = yield* Schema.decodeEffect(Theme)({ color: PAINT.color });
            const inputs = yield* Effect.forEach([50, 1000], (count) =>
                Effect.forEach(
                    Array.makeBy(count, (index) => Array.getUnsafe(files, Math.floor((index * files.length) / count))),
                    Effect.fnUntraced(function* (file: string) {
                        const master = yield* Effect.provideContext(Master.parse((yield* fs.readFileString(`${SYMBOLS_ROOT}${file}`)).replace('<svg ', '<svg fill="currentColor" ')), context);
                        return { name: basename(file, '.svg'), master, icon: Icon.of(master), covered: coverage(master) };
                    }),
                ).pipe(Effect.map((symbols) => [count, symbols] as const)),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('master.optimize symbols', {
                        work: (symbols) => run(Effect.forEach(symbols, ({ master }) => master.optimize())),
                        verify: (optimized, symbols) => {
                            assert.strictEqual(optimized.length, symbols.length);
                            assert.isTrue(Array.zipWith(optimized, symbols, (output, { master, covered }) => output.source.length <= master.source.length && Math.abs(coverage(output) - covered) < 1e-4).every(Boolean));
                        },
                        digest: (optimized) => optimized.map(Struct.get('source')),
                    }),
                    workload('SpriteSheet.build symbols', {
                        work: (symbols) =>
                            run(
                                SpriteSheet.build(
                                    Record.fromIterableWith(symbols, ({ name, master }) => [name, master]),
                                    { prefix: 'ic-' },
                                ),
                            ),
                        verify: ({ svg }, symbols) =>
                            assert.deepStrictEqual(
                                runSync(Stream.make(svg).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.pipeThroughChannel(Xml.elements(['svg', 'symbol'])), Stream.runCollect)).map((symbol) => [symbol.attributes['id'], paths(symbol)]),
                                Array.sortWith(symbols, Struct.get('name'), Order.String).map(({ name, master }) => [`ic-${name}`, paths(master.root)]),
                            ),
                        digest: Struct.get('svg'),
                    }),
                    workload('renderer.png symbols', {
                        work: (symbols) => run(Renderer.use((renderer) => Effect.forEach(symbols, ({ icon }) => renderer.png(icon, { theme, frame: FRAME })))),
                        verify: (images, symbols) => {
                            assert.strictEqual(images.length, symbols.length);
                            assert.isTrue(
                                Array.zipWith(images, symbols, (image, { covered }) => {
                                    const { width, height, channels, data, depth } = decode(image, { checkCrc: true });
                                    const opacity = data.values().reduce((total, channel, index) => (index % channels === 3 ? total + channel : total), 0);
                                    return (
                                        [width, height, channels, depth].every((value, index) => value === [FRAME.width, FRAME.height, PAINT.channels.length, Uint8Array.BYTES_PER_ELEMENT * 8][index]) &&
                                        Math.abs(opacity / (0xff * width * height) - covered) < 0.02 &&
                                        data.every((channel, index) => data[index - (index % channels) + 3] !== 0xff || channel === PAINT.channels[index % channels])
                                    );
                                }).every(Boolean),
                            );
                        },
                    }),
                ]),
            );
            const icon = Icon.of(yield* Effect.provideContext(Master.parse(yield* fs.readFileString(`${SYMBOLS_ROOT}home.svg`)), context));
            yield* Effect.promise(() =>
                Workload.measure(
                    bench,
                    [Array.make('ic07' as const), Array.make('ic07' as const, 'ic08' as const, 'ic09' as const, 'ic10' as const)].map((types) => [Number.sumAll(types.map((type) => APPLE_ICON_PIXELS[type] ** 2)), types] as const),
                    (workload) => [
                        workload('renderer.icns pixels', {
                            work: (types) => run(Renderer.use((renderer) => renderer.icns(icon, { types, theme }))),
                            verify: (bytes, types) => {
                                const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
                                const images = new Map(
                                    Array.unfold(8, (start) =>
                                        Option.map(Option.liftPredicate(start, Number.isLessThan(bytes.length)), (offset) => [[String.fromCharCode(...bytes.subarray(offset, offset + 4)), bytes.subarray(offset + 8, offset + view.getUint32(offset + 4))] as const, offset + view.getUint32(offset + 4)] as const),
                                    ),
                                );
                                assert.strictEqual(view.getUint32(4), bytes.length);
                                assert.deepStrictEqual(
                                    types.map((type) => Option.map(Option.fromUndefinedOr(images.get(type)), (png) => Struct.pick(decode(png, { checkCrc: true }), ['width', 'height']))),
                                    types.map((type) => Option.some({ width: APPLE_ICON_PIXELS[type], height: APPLE_ICON_PIXELS[type] })),
                                );
                            },
                        }),
                    ],
                ),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );
});
