import { assert, it } from '@effect/vitest';
import { TypeScale } from '@rasm/typography/scale';
import { Effect, Option, Schema, SchemaIssue } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LEADING_AND_TRACKING = {
    leading: [
        { size: 12, ratio: 1.75 },
        { size: 44, ratio: 1.25 },
    ],
    tracking: [
        { size: 12, em: 0 },
        { size: 44, em: -0.0625 },
    ],
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

it('steps a static scale by its ratio and holds leading and tracking at the outer point sizes past either end', () => {
    assert.deepStrictEqual(TypeScale.make({ ...LEADING_AND_TRACKING, progression: { _tag: 'Static', size: 16, ratio: 2 }, range: { negative: 1, positive: 2 } }).steps(), [
        { step: -1, size: { min: 8, max: 8 }, clamp: '0.5rem', leading: { min: 1.75, max: 1.75, clamp: '0.875rem' }, tracking: { min: 0, max: 0, clamp: '0rem' }, violation: Option.none() },
        { step: 0, size: { min: 16, max: 16 }, clamp: '1rem', leading: { min: 1.6875, max: 1.6875, clamp: '1.6875rem' }, tracking: { min: -0.0078125, max: -0.0078125, clamp: '-0.0078rem' }, violation: Option.none() },
        { step: 1, size: { min: 32, max: 32 }, clamp: '2rem', leading: { min: 1.4375, max: 1.4375, clamp: '2.875rem' }, tracking: { min: -0.0390625, max: -0.0390625, clamp: '-0.0781rem' }, violation: Option.none() },
        { step: 2, size: { min: 64, max: 64 }, clamp: '4rem', leading: { min: 1.25, max: 1.25, clamp: '5rem' }, tracking: { min: -0.0625, max: -0.0625, clamp: '-0.25rem' }, violation: Option.none() },
    ]);
});

it('interpolates a fluid scale between its viewport widths in container query units, leading and tracking following each end size', () => {
    assert.deepStrictEqual(
        TypeScale.make({ ...LEADING_AND_TRACKING, progression: { _tag: 'Fluid', width: { min: 320, max: 1280 }, size: { min: 16, max: 32 }, ratio: { min: 1.25, max: 2 }, relativeTo: 'container' }, range: { negative: 0, positive: 1 } }).steps(),
        [
            {
                step: 0,
                size: { min: 16, max: 32 },
                clamp: 'clamp(1rem, 0.6667rem + 1.6667cqi, 2rem)',
                leading: { min: 1.6875, max: 1.4375, clamp: 'clamp(1.6875rem, 1.2917rem + 1.9792cqi, 2.875rem)' },
                tracking: { min: -0.0078125, max: -0.0390625, clamp: 'clamp(-0.0781rem, 0.0156rem + -0.1172cqi, -0.0078rem)' },
                violation: Option.none(),
            },
            {
                step: 1,
                size: { min: 20, max: 64 },
                clamp: 'clamp(1.25rem, 0.3333rem + 4.5833cqi, 4rem)',
                leading: { min: 1.625, max: 1.25, clamp: 'clamp(2.0313rem, 1.0417rem + 4.9479cqi, 5rem)' },
                tracking: { min: -0.015625, max: -0.0625, clamp: 'clamp(-0.25rem, 0.0573rem + -0.3841cqi, -0.0195rem)' },
                violation: Option.some({ from: 975, to: 2211 }),
            },
        ],
    );
});

it.each([
    { max: 40, violations: [Option.none()] },
    { max: 41.6, violations: [Option.some({ from: 1220, to: 1720 })] },
])('reports the viewport widths where a fluid step from 16px to $max px across 320 to 1280 fails WCAG 1.4.4 resize at 500% zoom', ({ max, violations }) => {
    assert.deepStrictEqual(
        TypeScale.make({ ...LEADING_AND_TRACKING, progression: { _tag: 'Fluid', width: { min: 320, max: 1280 }, size: { min: 16, max }, ratio: { min: 1.25, max: 1.25 } }, range: { negative: 0, positive: 0 } })
            .steps()
            .map(({ violation }) => violation),
        violations,
    );
});

it.prop(
    'flags a fluid step as failing WCAG 1.4.4 resize exactly when it grows past 2.5 times across widths under 5 times apart',
    {
        width: Schema.Finite.check(Schema.isBetween({ minimum: 240, maximum: 800 })),
        widthRatio: Schema.Finite.check(Schema.isBetween({ minimum: 1.1, maximum: 4.9 })),
        size: Schema.Finite.check(Schema.isBetween({ minimum: 12, maximum: 24 })),
        growth: Schema.Union([Schema.Finite.check(Schema.isBetween({ minimum: 1.05, maximum: 2.4 })), Schema.Finite.check(Schema.isBetween({ minimum: 2.6, maximum: 4 }))]),
    },
    ({ width, widthRatio, size, growth }) => {
        assert.deepStrictEqual(
            TypeScale.make({ ...LEADING_AND_TRACKING, progression: { _tag: 'Fluid', width: { min: width, max: width * widthRatio }, size: { min: size, max: size * growth }, ratio: { min: 1.25, max: 1.25 } }, range: { negative: 0, positive: 0 } })
                .steps()
                .map(({ violation }) => Option.isSome(violation)),
            [growth > 2.5],
        );
    },
);

it.effect.each([
    {
        scale: { ...LEADING_AND_TRACKING, progression: { _tag: 'Fluid', width: { min: 640, max: 640 }, size: { min: 16, max: 20 }, ratio: { min: 1.2, max: 1.25 } }, range: { negative: 0, positive: 0 } },
        issues: [{ path: ['progression', 'width'], message: 'Expected min < max' }],
    },
    {
        scale: { ...LEADING_AND_TRACKING, progression: { _tag: 'Fluid', width: { min: 800, max: 640 }, size: { min: 16, max: 20 }, ratio: { min: 1.2, max: 1.25 } }, range: { negative: 0, positive: 0 } },
        issues: [{ path: ['progression', 'width'], message: 'Expected min < max' }],
    },
    {
        scale: {
            ...LEADING_AND_TRACKING,
            progression: { _tag: 'Static', size: 16, ratio: 1.25 },
            range: { negative: 0, positive: 0 },
            leading: [
                { size: 16, ratio: 1.5 },
                { size: 16, ratio: 1.4 },
            ],
        },
        issues: [{ path: ['leading'], message: 'Expected point sizes in ascending order' }],
    },
    {
        scale: {
            ...LEADING_AND_TRACKING,
            progression: { _tag: 'Static', size: 16, ratio: 1.25 },
            range: { negative: 0, positive: 0 },
            tracking: [
                { size: 24, em: 0 },
                { size: 16, em: 0.01 },
            ],
        },
        issues: [{ path: ['tracking'], message: 'Expected point sizes in ascending order' }],
    },
] as const)(
    'refuses a scale at $issues.0.path: $issues.0.message',
    Effect.fnUntraced(function* ({ scale, issues }) {
        assert.deepStrictEqual(SchemaIssue.makeFormatterStandardSchemaV1()(yield* Effect.flip(TypeScale.makeEffect(scale))).issues, issues);
    }),
);
