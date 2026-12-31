import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Grade } from '@rasm/color/image/grade';
import { spaces } from 'colorjs.io/fn';
import { Array, Result, Schema } from 'effect';
import { deviations } from '#/deviations';

// --- [VALUES] --------------------------------------------------------------------------

const { Matrix, WhiteBalance, Decision, Curves, HueCurves, GamutCompression, ToneMap, GradientMap } = Grade.Step.cases;
const { Neutral, Aces, Reinhard, Filmic, Display } = Grade.ToneCurve.cases;

const Stored = Schema.toCodecJson(Grade);

// --- [OPERATIONS] ----------------------------------------------------------------------

const applySteps = (steps: Grade['steps'], space: Color['space'], coords: readonly [number, number, number]) => Grade.make({ steps }).transform()(Color.of(space, coords)).coords;

// --- [FIXTURES] ------------------------------------------------------------------------

const DECISION = { slope: [1.2, 0.9, 1.1], offset: [0.02, -0.03, 0.05], power: [1.1, 0.95, 1.3], saturation: 1.4 } as const;

// --- [TESTS] ---------------------------------------------------------------------------

describe(Grade, () => {
    it.each([
        { name: 'a decision list', step: Decision.make(DECISION), space: spaces.sRGB, from: [0.5, 0.4, 0.2], to: [0.672167, 0.333017, 0.099896] },
        { name: 'a decision list past both ends', step: Decision.make(DECISION), space: spaces.sRGB, from: [-0.05, 0.3, 1.2], to: [-0.16982, 0.247031, 1.994151] },
        { name: 'a decision list that clamps', step: Decision.make({ ...DECISION, clamps: true }), space: spaces.sRGB, from: [-0.05, 0.3, 1.2], to: [0, 0.258234, 1] },
        { name: 'the ACES 1.3 gamut compression', step: GamutCompression.make({}), space: spaces.ACEScg, from: [0.9, 0.1, 0.05], to: [0.9, 0.112518, 0.063446] },
        { name: 'the ACES 1.3 gamut compression of a channel below zero', step: GamutCompression.make({}), space: spaces.ACEScg, from: [0.2, 0.7, -0.4], to: [0.2, 0.7, -0.007096] },
    ] as const)('applies $name as OpenColorIO 2.6.0 does', ({ step, space, from, to }) => {
        assert.deepStrictEqual(deviations(applySteps([step], space, from), to, 2e-6), []);
    });

    it.each([
        { name: 'the Khronos Neutral shader over bright light', curve: Neutral.make({}), from: [4, 1.5, 0.3], to: [0.983256, 0.554125, 0.348143] },
        { name: 'the Khronos Neutral shader below its shoulder', curve: Neutral.make({}), from: [0.5, 0.05, 0.2], to: [0.465625, 0.015625, 0.165625] },
        { name: 'the ACES fit of Stephen Hill', curve: Aces.make({}), from: [4, 1.5, 0.3], to: [0.95974, 0.755303, 0.391788] },
        { name: 'Reinhard with a white of 4', curve: Reinhard.make({ white: 4 }), from: [4, 1, 0], to: [1, 17 / 32, 0] },
        { name: 'the filmic curve of John Hable at its white', curve: Filmic.make({}), from: [5.6, 5.6, 0], to: [1, 1, 0] },
        { name: 'ITU-R BT.2390 from 1000 to 203 cd/m²', curve: Display.make({ black: 0.5 }), from: [0.5, 2, 1000 / 203], to: [0.502416, 0.959117, 1.003021] },
    ] as const)('maps tones as $name', ({ curve, from, to }) => {
        assert.deepStrictEqual(deviations(applySteps([ToneMap.make({ curve })], spaces.sRGB_Linear, from), to, 2e-6), []);
    });

    it.each([Neutral.make({}), Aces.make({}), Reinhard.make({}), Filmic.make({}), Display.make({})])('keeps the ratio of the channels of a bright color under $_tag where asked, in place of paling it', (curve) => {
        const [brightest] = Grade.make({ steps: [ToneMap.make({ curve })] })
            .transform()(Color.of(spaces.sRGB_Linear, [4, 2, 1]))
            .components();
        assert.deepStrictEqual(deviations(applySteps([ToneMap.make({ curve, preservesHue: 1 })], spaces.sRGB_Linear, [4, 2, 1]), [brightest, brightest / 2, brightest / 4], 1e-9), []);
    });

    it('leaves black and the light below its shoulder alone at either end of the compression of Khronos Neutral', () => {
        const mapped = [0, 1].map((compression) => applySteps([ToneMap.make({ curve: Neutral.make({ compression }) })], spaces.sRGB_Linear, [0, 0, 0]));
        assert.deepStrictEqual(deviations(mapped.flat(), [0, 0, 0, 0, 0, 0], 1e-9), []);
    });

    it('turns the picked neutral gray, and leaves its luminance', () => {
        const neutral = Color.of(spaces.sRGB, [0.8, 0.7, 0.6]);
        const balanced = Grade.make({ steps: [WhiteBalance.make({ neutral })] }).transform()(neutral);
        const [red, green, blue] = balanced.coords;
        assert.deepStrictEqual(deviations([red, blue], [green, green], 1e-4), []);
        assert.closeTo(balanced.luminance(), neutral.luminance(), 1e-6);
    });

    it.prop('draws a curve through its knots, in their order and with no overshoot', { rises: Schema.Array(Color.UnitInterval).check(Schema.isMinLength(3), Schema.isMaxLength(6)), position: Color.UnitInterval }, ({ rises, position }) => {
        const heights = Array.scan(rises, 0, (sum, rise) => sum + rise);
        const knots = heights.map((y, index) => ({ x: index / rises.length, y }));
        const evaluateCurve = (x: number) => applySteps([Curves.make({ master: knots })], spaces.sRGB, [x, x, x])[0] ?? Number.NaN;
        assert.deepStrictEqual(
            deviations(
                knots.map(({ x }) => evaluateCurve(x)),
                heights,
                1e-9,
            ),
            [],
        );
        const below = Math.min(Math.floor(position * rises.length), rises.length - 1);
        assert.isAtLeast(evaluateCurve(position), (heights[below] ?? 0) - 1e-9);
        assert.isAtMost(evaluateCurve(position), (heights[below + 1] ?? 0) + 1e-9);
    });

    it('changes the hues a curve names, across the turn from 360 to 0 degrees, and no gray', () => {
        const step = HueCurves.make({
            chroma: [
                { x: 10, y: 0 },
                { x: 60, y: 1 },
                { x: 320, y: 1 },
            ],
            lightness: [{ x: 0, y: 1 }],
        });
        const grade = Grade.make({ steps: [step] }).transform();
        const chroma = (hue: number) => grade(Color.of(spaces.OKLCH, [0.6, 0.1, hue])).components()[1];
        assert.deepStrictEqual(deviations([chroma(10), chroma(100), chroma(320)], [0, 0.1, 0.1], 1e-9), []);
        assert.isBelow(chroma(350), 0.09);
        assert.deepStrictEqual(deviations(applySteps([step], spaces.sRGB, [0.5, 0.5, 0.5]), [0.5, 0.5, 0.5], 1e-6), []);
    });

    it('grades by a joined list as by its parts in turn, and by one read back from JSON', () => {
        const first = Grade.make({
            name: 'Print',
            steps: [
                Decision.make(DECISION),
                WhiteBalance.make({ neutral: Color.of(spaces.sRGB, [0.8, 0.7, 0.6]) }),
                Matrix.make({
                    rows: [
                        [0.9, 0.1, 0],
                        [0, 1, 0],
                        [0, 0.2, 0.8],
                    ],
                }),
            ],
        });
        const second = Grade.make({
            steps: [
                Curves.make({
                    channels: [
                        null,
                        [
                            { x: 0, y: 0.1 },
                            { x: 1, y: 0.9 },
                        ],
                        null,
                    ],
                }),
                HueCurves.make({ hue: [{ x: 40, y: 20 }] }),
                GradientMap.make({ colors: [Color.black, Color.white], amount: 0.3 }),
                ToneMap.make({ curve: Aces.make({}), amount: 0.5 }),
            ],
        });
        const combined = Grade.make({ steps: [...first.steps, ...second.steps] });
        const decoded = Schema.decodeSync(Schema.fromJsonString(Grade))(Schema.encodeSync(Schema.fromJsonString(Grade))(combined));
        const color = Color.of(spaces.sRGB, [0.7, 0.4, 0.3], 0.5);
        const expected = second.transform()(first.transform()(color));
        [combined, decoded].forEach((grade) => assert.deepStrictEqual(deviations([...grade.transform()(color).coords, color.alpha], [...expected.coords, expected.alpha], 1e-9), []));
    });

    it.each([
        {
            name: 'knots that turn back',
            step: {
                _tag: 'Curves',
                master: [
                    { x: 0.5, y: 0 },
                    { x: 0.2, y: 1 },
                ],
            },
        },
        { name: 'one knot', step: { _tag: 'Curves', master: [{ x: 0.5, y: 0 }] } },
        {
            name: 'a hue past one turn',
            step: {
                _tag: 'HueCurves',
                chroma: [
                    { x: 10, y: 1 },
                    { x: 370, y: 0 },
                ],
            },
        },
        { name: 'a gamut limit no color lies past', step: { _tag: 'GamutCompression', limit: [1.147, 1, 1.312] } },
        { name: 'a threshold at the edge of its gamut', step: { _tag: 'GamutCompression', threshold: [1, 0.803, 0.88] } },
        { name: 'a power of zero', step: { _tag: 'Decision', power: [1, 0, 1] } },
        { name: 'a decision list over hue and chroma', step: { _tag: 'Decision', space: 'oklch' } },
        { name: 'a matrix over hue and chroma', step: { _tag: 'Matrix', space: 'oklch' } },
    ])('refuses a stored grade with $name, and reads the step without it', ({ step }) => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(Stored)({ steps: [step] })));
        assert.isTrue(Result.isSuccess(Schema.decodeResult(Stored)({ steps: [{ _tag: step._tag }] })));
    });
});
