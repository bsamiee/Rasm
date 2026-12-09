import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ColorError } from '@rasm/color/errors';
import conformance from 'color-space/conformance.json' with { type: 'json' };
import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Predicate, Result, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const assertCoords = (actual: readonly (number | null)[], expected: readonly number[], { tolerance, label }: { readonly tolerance: number | readonly number[]; readonly label: string }) =>
    Array.zip(actual, expected).forEach(([got, want], channel) => {
        assert.closeTo(got ?? Number.NaN, want, Predicate.isNumber(tolerance) ? tolerance : (tolerance[channel] ?? 0), `${label}[${channel}]`);
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/color colorimetry', () => {
    it.effect(
        'parses CSS Color 4 strings and Color.FromInput and computes P3 cusps, gamut mapping, and Okhsl',
        Effect.fnUntraced(function* () {
            const missingHue = yield* Effect.fromResult(Color.parse('oklch(65% 0.15 none)'));
            assert.strictEqual(missingHue.space, spaces.OKLCH);
            assert.isNull(missingHue.coords[2]);
            assertCoords([missingHue.coords[0] ?? null, missingHue.coords[1] ?? null], [0.65, 0.15], { tolerance: 1e-6, label: 'oklch' });

            const fromCss = yield* Effect.fromResult(Schema.decodeResult(Color.FromInput)('oklch(65% 0.15 270)'));
            assert.isTrue((yield* Effect.fromResult(Schema.decodeResult(Color.FromInput)(fromCss))).equals(fromCss));
            assert.isTrue(Result.isFailure(Schema.decodeResult(Color.FromInput)('not-a-color')));
            assert.strictEqual(Result.flip(Color.parse('not-a-color')).pipe(Result.getOrThrow)._tag, ColorError.identifier);

            const p3Red = Color.of(spaces.P3, [1, 0, 0]);
            const rec2020Green = yield* Effect.fromResult(Color.parse('color(rec2020 0 1 0)'));
            assert.isFalse(p3Red.inGamut(spaces.sRGB));
            assert.isFalse(rec2020Green.inGamut(spaces.sRGB));
            assert.isTrue(p3Red.toGamut({ space: spaces.sRGB, method: 'css' }).inGamut(spaces.sRGB));
            assert.isTrue(rec2020Green.toGamut({ space: spaces.sRGB, method: 'raytrace' }).inGamut(spaces.sRGB));
            assert.deepStrictEqual(
                [p3Red.coords, rec2020Green.coords],
                [
                    [1, 0, 0],
                    [0, 1, 0],
                ],
            );

            assert.isFalse(Color.gamuts.P3.cusp(29).inGamut(spaces.sRGB));
            assert.isTrue(Color.gamuts.sRGB.cusp(29).inGamut(spaces.sRGB, 1e-4));
            assert.isFalse(Color.of(spaces.OKLCH, [0.65, 0.4, 29]).toGamut({ space: spaces.P3, method: spaces.OKLCH_sRGB.method }).inGamut(spaces.sRGB));

            const okhslP3 = p3Red.to(Color.gamuts.P3.okhsl);
            assert.closeTo(okhslP3.coords[1] ?? Number.NaN, 1, 1e-3, 'P3 primary Okhsl S');
            assertCoords(okhslP3.to(spaces.P3).coords, [1, 0, 0], { tolerance: 2e-3, label: 'Okhsl P3 roundtrip' });
        }),
    );

    it.effect.each([
        { label: 'srgb->lab', css: '#7654cd', from: 'rgb', to: 'lab', input: [118, 84, 205], target: spaces.Lab, tolerance: 0.05 },
        { label: 'srgb->p3', css: 'rgb(255 0 0)', from: 'rgb', to: 'p3', input: [255, 0, 0], target: spaces.P3, tolerance: 1e-4 },
        { label: 'p3->oklch', css: 'color(display-p3 1 1 0)', from: 'p3', to: 'oklch', input: [1, 1, 0], target: spaces.OKLCH, tolerance: [1e-3, 1e-3, 0.1] },
        { label: 'oklch->p3', css: 'oklch(65% 0.15 270)', from: 'oklch', to: 'p3', input: [0.65, 0.15, 270], target: spaces.P3, tolerance: 1e-3 },
    ])(
        'matches color-space conformance vector $label',
        Effect.fnUntraced(function* ({ label, css, from, to, input, target, tolerance }) {
            const row = yield* Effect.fromOption(Array.findFirst(conformance.rows, (entry) => entry.f === from && entry.t === to && entry.in.length === input.length && entry.in.every((value, index) => value === input[index])));
            const actual = (yield* Effect.fromResult(Color.parse(css))).to(target);
            assertCoords(actual.coords, row.out, { tolerance, label });
        }),
    );

    it.effect(
        'computes alpha-composited WCAG/APCA contrast, compositeOver, and in-gamut contrast solving',
        Effect.fnUntraced(function* () {
            const semiBlack = yield* Effect.fromResult(Color.parse('rgba(0, 0, 0, 0.5)'));
            const white = Color.of(spaces.sRGB, [1, 1, 1]);
            const black = Color.of(spaces.sRGB, [0, 0, 0]);
            const composited = Color.of(spaces.sRGB, [0, 0, 0], 0.5).compositeOver(white);
            assert.strictEqual(composited.alpha, 1);
            assert.closeTo(composited.coords[0] ?? Number.NaN, 0.5, 1e-6, 'compositeOver sRGB R');
            assert.closeTo(semiBlack.contrast(white), 3.9767, 0.05, 'WCAG');
            assert.isAbove(semiBlack.contrast(white, 'APCA'), 50);
            assert.isBelow(white.contrast(black, 'APCA'), -100);

            const solved = Color.of(spaces.sRGB, [0.45, 0.58, 0.92]).withContrast([white], { level: { WCAG21: 7 } });
            assert.isAtLeast(solved.contrast(white), 7);
            assert.isTrue(solved.inGamut(spaces.sRGB));
        }),
    );
});
