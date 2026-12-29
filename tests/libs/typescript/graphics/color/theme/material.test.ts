import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { AdaptiveColor } from '@rasm/color/theme/adaptive';
import { material } from '@rasm/color/theme/material';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { ViewingConditions } from '@rasm/color/vision/viewing-conditions';
import { spaces } from 'colorjs.io/fn';
import { Array, Number, Option, Record, Result, Schema, Struct } from 'effect';
import { deviations } from '#/deviations';

// --- [FIXTURES] ------------------------------------------------------------------------

const MODES = Struct.keys(AdaptiveColor.fields);
const BACKDROPS = [Color.black, Color.white] as const;

const GLARED = ViewingConditions.of({ white: Color.white, luminance: 80, surround: 4, glare: 0.03 }, Color.of(spaces.sRGB_Linear, [0.2, 0.2, 0.2]));

const cover = ({ fills }: Result.Result.Success<ReturnType<typeof material>>, mode: keyof typeof AdaptiveColor.fields, relief = 0) => Array.flatMap(fills, ({ [mode]: fill }) => Array.map(BACKDROPS, (backdrop) => fill.withAlpha((fill.alpha ?? 1) - relief).compositeOver(backdrop)));

// --- [TESTS] ---------------------------------------------------------------------------

describe(material, () => {
    it.prop(
        'covers its backdrops as far as its text needs, and no further',
        { hue: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 360 })), mode: Schema.Literals(MODES), contrast: ColorScheme.fields.contrast },
        ({ hue, mode, contrast }) => {
            const scheme = Result.getOrThrow(ColorScheme.derive({ tones: { accent: Color.of(spaces.OKLCH, [0.62, 0.15, hue]) }, contrast, gamut: 'P3' }));
            const glass = Result.getOrThrow(material(scheme, { backdrops: BACKDROPS, mixRatios: [0.6, 0.1] }));
            const inks = Record.values(Struct.pick(scheme.colors, ['neutral-text', 'muted', 'accent-text'])).map((pair) => pair[mode]);
            const reading = { requirement: Option.getOrThrow(scheme.requirement('muted')), view: scheme.viewing[mode].view() };
            const readable = (relief: number) => {
                const surfaces = cover(glass, mode, relief);
                return inks.every((ink) => ink.meetsMinimum(surfaces, reading));
            };
            assert.deepStrictEqual([readable(0), readable(0.01)], [true, false]);
        },
        { arbitrary: { runs: 12, seed: 42 } },
    );

    it('draws its rims at their visible distance through the glare of its viewer', () => {
        const scheme = ColorScheme.default;
        const glass = Result.getOrThrow(material(scheme, { backdrops: BACKDROPS, viewing: Struct.Record(MODES, GLARED) }));
        const { light, dark } = scheme.colors.canvas;
        assert.deepStrictEqual(
            deviations(
                [GLARED.distance(light, glass.specular.light.compositeOver(light)), GLARED.distance(dark, glass.specular.dark.compositeOver(dark)), ...MODES.map((mode) => Number.ReducerMin.combineAll(Array.map(cover(glass, mode), (surface) => GLARED.distance(surface, glass.hairline[mode].compositeOver(surface)))))],
                [light.deltaE(Color.white, 'OK') / 2, 4 * Color.jnd, 2 * Color.jnd, 2 * Color.jnd],
                1e-3,
            ),
            [],
        );
    });

    it('refuses a contrast no color reaches', () => {
        const error = material(ColorScheme.default, { backdrops: BACKDROPS, requirement: { WCAG21: 22 } }).pipe(Result.flip, Result.getOrThrow);
        assert.match(error.message, /^(?:dark|light) (?:accent-text|muted|neutral-text) on material: unsolved \(measure WCAG21, required 22, reached \d/v);
    });
});
