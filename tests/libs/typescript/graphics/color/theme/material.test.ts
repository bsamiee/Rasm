import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Material } from '@rasm/color/theme/material';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { ViewingConditions } from '@rasm/color/vision/viewing-conditions';
import { spaces } from 'colorjs.io/fn';
import { Array, Number, Option, Result, Schema } from 'effect';
import { deviations } from '#/deviations';

// --- [TYPES] ---------------------------------------------------------------------------

const Hue = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 360 }));

// --- [FIXTURES] ------------------------------------------------------------------------

const WHITE = Color.of(spaces.sRGB, [1, 1, 1]);
const BACKDROPS = [Color.of(spaces.sRGB, [0, 0, 0]), WHITE] as const;
const GLARED = ViewingConditions.of({ white: WHITE, luminance: 80, surround: 4, glare: 0.03 }, Color.of(spaces.sRGB_Linear, [0.2, 0.2, 0.2]));
const cover = (stops: Array.NonEmptyReadonlyArray<Color>) => Array.flatMap(stops, (stop) => Array.map(BACKDROPS, (backdrop) => stop.compositeOver(backdrop)));

// --- [TESTS] ---------------------------------------------------------------------------

describe('Material', () => {
    it('holds the inks of a High contrast scheme at WCAG AAA and Lc 75 over black and white', () => {
        const scheme = Result.getOrThrow(ColorScheme.solve('light', { contrast: { _tag: 'High' } }));
        const { light, dark } = Result.getOrThrow(Material.glass({ scheme, backdrops: BACKDROPS, tintStops: [0.6, 0.1], gamut: Color.gamuts.P3 }));
        const pairs = [light, dark].flatMap(({ start, end, ink, inkMuted, ring }) => Array.cartesian([ink, inkMuted, ring], cover([start, end])));
        assert.isAtLeast(Number.ReducerMin.combineAll(pairs.map(([ink, surface]) => ink.contrast(surface))), 7);
        assert.isAtLeast(Number.ReducerMin.combineAll(pairs.map(([ink, surface]) => Math.abs(ink.contrast(surface, 'APCA')))), 75);
        assert.deepStrictEqual([light.opaque.space, dark.opaque.space], [spaces.P3, spaces.P3]);
    });

    it.prop(
        'covers its backdrops no more than the contrast of its inks needs',
        { surface: Hue, accent: Hue, chroma: Schema.Finite.check(Schema.isBetween({ minimum: 0.05, maximum: 0.2 })) },
        ({ surface, accent, chroma }) => {
            const scheme = Result.getOrThrow(ColorScheme.derive({ tones: { accent: Color.of(spaces.OKLCH, [0.62, chroma, accent]) }, variant: { _tag: 'Tonal', source: Color.of(spaces.OKLCH, [0.64, chroma, surface]) } }));
            const [{ light, dark }, scrim] = Result.getOrThrow(Result.all([Material.glass({ scheme, backdrops: BACKDROPS }), Material.scrim({ scheme, backdrops: BACKDROPS })]));
            const level = Option.getOrThrow(scheme.level('muted'));
            const readable = (relief: number) =>
                [...[light, dark].map(({ start, end, ink, inkMuted, ring }) => ({ stops: Array.make(start, end), inks: [ink, inkMuted, ring] })), { stops: Array.of(scrim.fill), inks: [scrim.ink, scrim.inkMuted] }].map(({ stops, inks }) => {
                    const surfaces = cover(Array.map(stops, (stop) => stop.withAlpha((stop.alpha ?? 1) - relief)));
                    return inks.every((ink) => ink.meetsMinimum(surfaces, level));
                });
            assert.deepStrictEqual([readable(0), readable(0.01)], [Array.replicate(true, 3), Array.replicate(false, 3)]);
        },
        { arbitrary: { runs: 10, seed: 42 } },
    );

    it('draws its rims at their visible distance through the glare of its viewer', () => {
        const { light, dark } = Result.getOrThrow(Material.glass({ scheme: ColorScheme.default, backdrops: BACKDROPS, viewing: GLARED }));
        assert.deepStrictEqual(
            deviations(
                [light, dark].map(({ opaque, specular }) => GLARED.distance(opaque, specular.compositeOver(opaque))),
                [light.opaque.deltaE(WHITE, 'OK') / 2, 4 * Color.jnd],
                1e-3,
            ),
            [],
        );
        assert.deepStrictEqual(
            deviations(
                [light, dark].map(({ start, end, hairline }) => Number.ReducerMin.combineAll(Array.map(cover([start, end]), (surface) => GLARED.distance(surface, hairline.compositeOver(surface))))),
                [2 * Color.jnd, 2 * Color.jnd],
                1e-3,
            ),
            [],
        );
    });

    it.each([
        { name: 'dark unless asked', mode: undefined, canvas: ColorScheme.default.colors.canvas.dark },
        { name: 'light when asked', mode: 'light', canvas: ColorScheme.default.colors.canvas.light },
    ] as const)('fills a scrim $name', ({ mode, canvas }) => {
        assert.isBelow(Result.getOrThrow(Material.scrim({ scheme: ColorScheme.default, backdrops: BACKDROPS, mode })).opaque.deltaE(canvas, 'OK'), 1e-6);
    });

    it('refuses a contrast no color reaches, naming the surface', () => {
        const options = { scheme: ColorScheme.default, backdrops: BACKDROPS, level: { WCAG21: 22 } };
        const errors = [Material.glass(options).pipe(Result.flip, Result.getOrThrow), Material.scrim(options).pipe(Result.flip, Result.getOrThrow)];
        assert.deepStrictEqual(
            errors.map(({ reason, subject }) => [reason._tag, subject]),
            [
                ['Unsolved', 'glass light'],
                ['Unsolved', 'scrim dark'],
            ],
        );
    });
});
