import { Color } from '@rasm/color/color';
import { GamutBoundary } from '@rasm/color/icc/gamut-boundary';
import { Raster } from '@rasm/color/image/raster';
import { type PlainColorObject, spaces, to } from 'colorjs.io/fn';
import { Array, Number, Option, Record, Schema } from 'effect';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WIDTH = 128;
const HEIGHT = 128;
const RASTER = Raster.make({
    width: WIDTH,
    height: HEIGHT,
    space: spaces.sRGB,
    channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }),
    data: Uint8ClampedArray.from({ length: WIDTH * HEIGHT * 4 }, (_, index) => (index * 37) % 256),
});
const BOUNDARY = GamutBoundary.fromSurface(
    Array.makeBy(1024, (index): PlainColorObject => {
        const angle = (index / 1024) * Math.PI * 2;
        return { space: spaces.sRGB, coords: [(Math.sin(angle) + 1) / 2, (Math.cos(angle * 3) + 1) / 2, (index % 32) / 31], alpha: 1 };
    }),
    Schema.decodeSync(GamutBoundary.Resolution)(32),
);
const SAMPLE_COLORS = Array.makeBy(512, (index) => Color.of(spaces.sRGB, [(index % 16) / 15, ((index * 7) % 16) / 15, ((index * 13) % 16) / 15]));
const HUE_QUERIES = Array.makeBy(1000, (index) => ({ lightness: ((index * 17) % 100) / 100, hue: (index * 29) % 360 }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const naiveChromaAt = (items: (typeof BOUNDARY.hues)[number]['boundary'], lightness: number) =>
    Option.map(
        Array.findFirst(Array.window(items, 2), ([[low], [high]]) => Number.between(lightness, { minimum: low, maximum: high })),
        ([[low, lower], [high, upper]]) => lower + (upper - lower) * Option.getOrElse(Number.divide(lightness - low, high - low), () => 0),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/color hot paths', () => {
    it('maps 128x128 RGBA raster pixels in a single pass faster than toPlain/flatMap', async ({ bench }) => {
        const result = await bench.compare(
            bench('Raster.map (single-pass)', () => RASTER.map(spaces.sRGB, ({ coords: [r, g, b], alpha }) => ({ space: spaces.sRGB, coords: [1 - (r ?? 0), 1 - (g ?? 0), 1 - (b ?? 0)], alpha }))),
            bench('Raster.map (toPlain/flatMap baseline)', () => {
                const scale = Raster.scale(RASTER.data);
                const { order } = RASTER.channels;
                const readers = (['r', 'g', 'b', 'a'] as const).map((channel) =>
                    Option.match(
                        Array.findFirstIndex(order, (held) => held === channel),
                        { onNone: () => () => 1, onSome: (index) => (pixel: number) => (RASTER.data[pixel * order.length + index] ?? 0) / scale },
                    ),
                );
                return Raster.make({
                    width: RASTER.width,
                    height: RASTER.height,
                    space: spaces.sRGB,
                    channels: RASTER.channels,
                    data: Uint8ClampedArray.from(
                        Array.makeBy(RASTER.width * RASTER.height, (pixel): PlainColorObject => {
                            const [r = 0, g = 0, b = 0, alpha = 1] = readers.map((read) => read(pixel));
                            return { space: RASTER.space, coords: [r, g, b], alpha };
                        })
                            .map(({ coords: [r, g, b], alpha }) => ({ space: spaces.sRGB, coords: [1 - (r ?? 0), 1 - (g ?? 0), 1 - (b ?? 0)], alpha }))
                            .flatMap(({ coords, alpha }) => [...coords, alpha ?? 1].map((channel) => Math.round(Number.clamp(channel * 255, { minimum: 0, maximum: 255 })))),
                    ),
                });
            }),
            { iterations: 15, warmupIterations: 3 },
        );
        expect(result.get('Raster.map (single-pass)')).toBeFasterThan(result.get('Raster.map (toPlain/flatMap baseline)'));
    });

    it('reorders 128x128 RGBA channels directly faster than Array.makeBy/flat', async ({ bench }) => {
        const order = ['b', 'g', 'r', 'a'] as const;
        const result = await bench.compare(
            bench('Raster.reorder (direct)', () => RASTER.reorder(order)),
            bench('Raster.reorder (Array.makeBy/flat baseline)', () => {
                const source = RASTER.channels.order;
                const positions = order.map((channel) => Array.findFirstIndex(source, (held) => held === channel));
                return Raster.make({
                    width: RASTER.width,
                    height: RASTER.height,
                    space: RASTER.space,
                    channels: Raster.Channels.cases.Straight.make({ order }),
                    data: Uint8ClampedArray.from(
                        Array.makeBy(RASTER.width * RASTER.height, (pixel) =>
                            positions.map((position) =>
                                Option.match(position, {
                                    onNone: () => 255,
                                    onSome: (index) => RASTER.data[pixel * source.length + index] ?? 0,
                                }),
                            ),
                        ).flat(),
                    ),
                });
            }),
            { iterations: 20, warmupIterations: 3 },
        );
        expect(result.get('Raster.reorder (direct)')).toBeFasterThan(result.get('Raster.reorder (Array.makeBy/flat baseline)'));
    });

    it('queries GamutBoundary.maxChroma with binary search faster than Array.window linear scan', async ({ bench }) => {
        const result = await bench.compare(
            bench('GamutBoundary.maxChroma (binary search)', () => HUE_QUERIES.reduce((sum, { lightness, hue }) => sum + BOUNDARY.maxChroma(lightness, hue), 0)),
            bench('GamutBoundary.maxChroma (Array.window linear baseline)', () =>
                HUE_QUERIES.reduce((sum, { lightness, hue }) => {
                    const index = Option.getOrElse(
                        Array.findLastIndex(BOUNDARY.hues, (leaf) => leaf.hue <= hue),
                        () => BOUNDARY.hues.length - 1,
                    );
                    const below = Array.getUnsafe(BOUNDARY.hues, index);
                    const above = Array.getUnsafe(BOUNDARY.hues, (index + 1) % BOUNDARY.hues.length);
                    return (
                        sum +
                        naiveChromaAt(below.boundary, lightness).pipe(
                            Option.zipWith(naiveChromaAt(above.boundary, lightness), (low, high) => low + (high - low) * Option.getOrElse(Number.divide(hue - below.hue, above.hue - below.hue), () => 0)),
                            Option.getOrElse(() => 0),
                        )
                    );
                }, 0)),
            { iterations: 30, warmupIterations: 5 },
        );
        expect(result.get('GamutBoundary.maxChroma (binary search)')).toBeFasterThan(result.get('GamutBoundary.maxChroma (Array.window linear baseline)'));
    });

    it('converts non-polar sRGB colors to OKLab without redundant polar powerless scans', async ({ bench }) => {
        const result = await bench.compare(
            bench('Color.to (OKLab fast path)', () => SAMPLE_COLORS.map((color) => color.to(spaces.OKLab))),
            bench('Color.to (pre-pass polar scan baseline)', () =>
                SAMPLE_COLORS.map((color) => {
                    Record.values(color.space.coords).map(({ range, refRange }) => (range ?? refRange)?.[1] ?? 1);
                    const converted = Color.fromPlain(to(color.toPlain(), spaces.OKLab));
                    Record.values(converted.space.coords).map(({ range, refRange }) => (range ?? refRange)?.[1] ?? 1);
                    return converted;
                })),
            { iterations: 25, warmupIterations: 5 },
        );
        expect(result.get('Color.to (OKLab fast path)')).toBeFasterThan(result.get('Color.to (pre-pass polar scan baseline)'));
    });
});
