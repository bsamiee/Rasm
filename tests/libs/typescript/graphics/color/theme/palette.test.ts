import { execFileSync } from 'node:child_process';
import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { AdobeSwatches } from '@rasm/color/formats/adobe-swatches';
import { Dtcg } from '@rasm/color/formats/dtcg';
import { Palette } from '@rasm/color/theme/palette';
import { ColorSpace, spaces } from 'colorjs.io/fn';
import { Array, Function, Record, Result, Schema } from 'effect';
import { deviations } from '#/deviations';

// --- [FIXTURES] ------------------------------------------------------------------------

const SPACES = Record.values(spaces);

const inInk = (color: Color) => (color.space === spaces.Lab ? color : color.toGamut({ space: spaces.sRGB }));

const FORMATS = [
    { codec: AdobeSwatches(), step: 2 ** -23, toStored: inInk, allows: Function.constTrue },
    { codec: AdobeSwatches({ format: 'aco' }), step: 1 / 20_000, toStored: inInk, allows: Function.constTrue },
    { codec: Dtcg(), step: 1e-9, toStored: Function.identity<Color>, allows: (name: string) => name !== '' && !/^\$|[.\{\}]/v.test(name) },
].map(({ codec, ...format }) => ({ ...format, encode: Schema.encodeUnknownResult(codec), decode: Schema.decodeUnknownResult(codec) }));

// --- [TESTS] ---------------------------------------------------------------------------

describe(Palette, () => {
    it.each([
        { rule: Palette.Harmony.cases.Complementary.make({}), hues: [60, 240] },
        { rule: Palette.Harmony.cases.Triadic.make({}), hues: [60, 180, 300] },
        { rule: Palette.Harmony.cases.Analogous.make({ angle: 30 }), hues: [30, 60, 90] },
        { rule: Palette.Harmony.cases.SplitComplementary.make({ angle: 30 }), hues: [60, 210, 270] },
    ])('turns the hue of a seed alone for $rule._tag harmony', ({ rule, hues }) => {
        const { swatches } = Palette.fromHarmony(Color.of(spaces.OKLCH, [0.6, 0.05, 60]), rule);
        assert.deepStrictEqual(
            deviations(
                swatches.flatMap(({ value }) => Palette.Swatch.fields.value.match(value, { Color: ({ color }) => color.coords, Cmyk: Array.empty<number>, Gray: Array.empty<number> })),
                hues.flatMap((hue) => [0.6, 0.05, hue]),
                1e-4,
            ),
            [],
        );
    });

    it('names the swatches of a harmony alike on every machine', () => {
        const script = "import { Color } from '@rasm/color/color'; import { Palette } from '@rasm/color/theme/palette'; console.log(Palette.fromHarmony(Color.white, { _tag: 'Analogous', angle: 22.5 }).swatches.map(({ name }) => name).join());";
        assert.strictEqual(execFileSync(process.execPath, ['--input-type=module', '--eval', script], { cwd: import.meta.dirname, env: { LC_ALL: 'fa_IR.UTF-8' }, encoding: 'utf-8' }), '-22.5\u00B0,0\u00B0,+22.5\u00B0\n');
    });

    it.prop(
        'comes back from each file format within its step and under its name, or is refused for a name the format forbids',
        { space: Schema.Literals(SPACES.map(({ id }) => id)), rgb: Schema.Tuple([Color.UnitInterval, Color.UnitInterval, Color.UnitInterval]), turns: Schema.Literals([-1, 0, 1]), name: Schema.String },
        ({ space, rgb, turns, name }) => {
            const { coords, ...plain } = Color.of(spaces.REC_2020, rgb).to(ColorSpace.get(space));
            const [first, second, third] = coords.map((coord, axis) => (axis === plain.space.hueIndex && coord !== null ? coord + 360 * turns : coord));
            const color = Color.of(plain.space, [first ?? null, second ?? null, third ?? null]);
            const palette = Palette.make({ swatches: [Palette.Swatch.make({ name, value: { _tag: 'Color', color } })] });
            const [basis, unit] = color.space === spaces.Lab ? ([spaces.Lab, 100] as const) : ([spaces.sRGB, 1] as const);
            FORMATS.forEach(({ encode, decode, step, toStored, allows }) => {
                const decoded = Result.flatMap(encode(palette), decode);
                const roundTrip = Result.match(decoded, { onFailure: () => [], onSuccess: ({ swatches }) => swatches.map((swatch) => [swatch.name, swatch.value._tag === 'Color' ? deviations(swatch.value.color.to(basis).coords, toStored(color).to(basis).coords, step * unit) : swatch.value]) });
                assert.deepStrictEqual(roundTrip, allows(name) ? [[name, []]] : []);
            });
        },
    );
});
