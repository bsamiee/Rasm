import { basename } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { IconFamily } from '@rasm/iconography/family';
import { Frame } from '@rasm/iconography/rendering/frame';
import { Renderer } from '@rasm/iconography/rendering/renderer';
import { Resvg } from '@rasm/iconography/rendering/resvg.node';
import { IconTheme } from '@rasm/iconography/rendering/theme';
import { Master } from '@rasm/iconography/source/master';
import { SpriteSheet } from '@rasm/iconography/sprite/sheet';
import { Path } from '@rasm/vector/path';
import { Region } from '@rasm/vector/region';
import { Array, Effect, FileSystem, Layer, Order, Record, Result, Schema, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { decode } from 'fast-png';
import { assert, describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const SYMBOLS_ROOT = fileURLToPath(new URL('outlined/', import.meta.resolve('@material-symbols/svg-400/package.json')));
const OUTLINE = /\bd="(?<data>[^"]+)"/v;
const PAINT = { color: '#1a2b3c', channels: [0x1a, 0x2b, 0x3c, 0xff] };
const FRAME = Frame.cases.Contain.make({ width: 96, height: 96 });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOutline = Schema.decodeUnknownEffect(Path.Svg);
const paths = (element: Xml.Element) => Master.descendants(element).flatMap(({ name, attributes }) => (name === 'path' ? [attributes['d']] : []));

// --- [FIXTURES] ------------------------------------------------------------------------

const RENDER_LAYER = Layer.provideMerge(Resvg.layer(), layer);

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/iconography', () => {
    it('sprite sheets and icon images of a symbol set', { timeout: 900_000 }, ({ bench }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(RENDER_LAYER);
            const run = Effect.runPromiseWith(context);
            const fs = yield* Effect.provideContext(FileSystem.FileSystem, context);
            const files = (yield* fs.readDirectory(SYMBOLS_ROOT)).filter((file) => file.endsWith('.svg') && !file.endsWith('-fill.svg')).toSorted(Order.String);
            const theme = yield* Schema.decodeEffect(IconTheme)({ color: PAINT.color });
            const inputs = yield* Effect.forEach([50, 1000], (count) =>
                Effect.forEach(
                    Array.makeBy(count, (index) => Array.getUnsafe(files, Math.floor((index * files.length) / count))),
                    Effect.fnUntraced(function* (file: string) {
                        const master = yield* Master.parse((yield* fs.readFileString(`${SYMBOLS_ROOT}${file}`)).replace('<svg ', '<svg fill="currentColor" '));
                        return { name: basename(file, '.svg'), master, icon: IconFamily.of(master), covered: Region.of(yield* decodeOutline(OUTLINE.exec(master.source)?.groups?.['data'])).area() / master.viewBox.area };
                    }),
                ).pipe(Effect.map((symbols) => [count, symbols] as const)),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('SpriteSheet.build symbols', {
                        work: (symbols) =>
                            run(
                                SpriteSheet.build(
                                    Record.fromIterableWith(symbols, ({ name, icon }) => [name, icon]),
                                    { prefix: 'ic-' },
                                ),
                            ),
                        verify: ({ svg }, symbols) =>
                            assert.deepStrictEqual(
                                Xml.parse(svg)
                                    .pipe(Result.getOrThrow, Xml.children('symbol'))
                                    .map((symbol) => [symbol.attributes['id'], paths(symbol)]),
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
        }).pipe(Effect.scoped, Effect.runPromise),
    );
});
