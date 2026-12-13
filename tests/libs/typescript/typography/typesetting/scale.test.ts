import { assert, describe, it } from '@effect/vitest';
import { TypeScale } from '@rasm/typography/scale';
import { Option, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BASE = {
    range: { negative: 1, positive: 2 },
    leading: [
        { size: 12, ratio: 1.5 },
        { size: 32, ratio: 1.2 },
    ],
    tracking: [
        { size: 12, em: 0.01 },
        { size: 32, em: -0.02 },
    ],
} as const;

const REM_PATTERN = /^-?\d+(?:\.\d+)?rem$/u;

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/typography TypeScale fluid and static scales', () => {
    it('emits static rem values without NaN, Infinity, or -0rem for Static progression and zero range', () => {
        const steps = TypeScale.make({ ...BASE, progression: { _tag: 'Static', size: 16, ratio: 1.25 } }).steps();
        assert.deepStrictEqual(
            steps.map(({ step, size, clamp }) => ({ step, size, clamp })),
            [
                { step: -1, size: { min: 12.8, max: 12.8 }, clamp: '0.8rem' },
                { step: 0, size: { min: 16, max: 16 }, clamp: '1rem' },
                { step: 1, size: { min: 20, max: 20 }, clamp: '1.25rem' },
                { step: 2, size: { min: 25, max: 25 }, clamp: '1.5625rem' },
            ],
        );
        steps.forEach(({ clamp, leading, tracking, violation }) => {
            assert.isTrue(Option.isNone(violation));
            [clamp, leading.clamp, tracking.clamp].forEach((token) => assert.match(token, REM_PATTERN));
            assert.strictEqual(leading.min, leading.max);
            assert.strictEqual(tracking.min, tracking.max);
        });

        const zeroRange = TypeScale.make({ progression: { _tag: 'Static', size: 16, ratio: 1.25 }, range: { negative: 0, positive: 0 }, leading: [{ size: 16, ratio: 1.4 }], tracking: [{ size: 16, em: -1e-6 }] }).steps();
        assert.deepStrictEqual(
            zeroRange.map(({ step, tracking }) => ({ step, tracking: tracking.clamp })),
            [{ step: 0, tracking: '0rem' }],
        );
    });

    it.each([
        { label: 'equal fluid width bounds', patch: { progression: { _tag: 'Fluid', width: { min: 640, max: 640 }, size: { min: 16, max: 16 }, ratio: { min: 1.25, max: 1.25 } } } },
        { label: 'inverted fluid width bounds', patch: { progression: { _tag: 'Fluid', width: { min: 800, max: 640 }, size: { min: 16, max: 18 }, ratio: { min: 1.2, max: 1.25 } } } },
        { label: 'non-growing static ratio', patch: { progression: { _tag: 'Static', size: 16, ratio: 1 } } },
        {
            label: 'non-ascending leading stops',
            patch: {
                progression: { _tag: 'Static', size: 16, ratio: 1.25 },
                leading: [
                    { size: 24, ratio: 1.4 },
                    { size: 16, ratio: 1.5 },
                ],
            },
        },
    ] as const)('rejects $label', ({ patch }) => {
        assert.throws(() => {
            TypeScale.make({ ...BASE, ...patch });
        });
    });

    it('interpolates fluid sizes and metrics, honors relativeTo, and reports WCAG resize violations', () => {
        const steps = TypeScale.make({
            ...BASE,
            progression: { _tag: 'Fluid', width: { min: 320, max: 1280 }, size: { min: 16, max: 20 }, ratio: { min: 1.2, max: 1.25 }, relativeTo: 'container' },
            leading: [
                { size: 14, ratio: 1.6 },
                { size: 32, ratio: 1.2 },
            ],
            tracking: [
                { size: 14, em: 0.01 },
                { size: 32, em: -0.02 },
            ],
        }).steps();
        assert.deepStrictEqual(
            steps.map(({ step, size }) => ({ step, size })),
            [
                { step: -1, size: { min: 13.3333, max: 16 } },
                { step: 0, size: { min: 16, max: 20 } },
                { step: 1, size: { min: 19.2, max: 25 } },
                { step: 2, size: { min: 23.04, max: 31.25 } },
            ],
        );
        steps.forEach(({ clamp, leading, tracking }) => {
            assert.include(clamp, 'cqi');
            [clamp, leading.clamp, tracking.clamp].forEach((token) => assert.include(token, 'clamp('));
        });

        const [below, base] = steps;
        assert.isDefined(below);
        assert.isDefined(base);
        assert.strictEqual(below.leading.min, 1.6);
        assert.strictEqual(below.tracking.min, 0.01);
        assert.closeTo(base.leading.min, 1.5555555556, 1e-6);
        assert.closeTo(base.leading.max, 1.4666666667, 1e-6);
        assert.closeTo(base.tracking.min, 0.0066666667, 1e-6);
        assert.closeTo(base.tracking.max, 0, 1e-6);

        const extreme = TypeScale.make({ ...BASE, progression: { _tag: 'Fluid', width: { min: 320, max: 1920 }, size: { min: 12, max: 60 }, ratio: { min: 1.1, max: 1.2 } }, range: { negative: 0, positive: 1 } }).steps();
        assert.isTrue(extreme.some(({ violation }) => Option.isSome(violation)));
    });

    it.prop(
        'emits finite static rem tokens across arbitrary Static TypeScale parameters',
        { size: Schema.Finite.check(Schema.isBetween({ minimum: 10, maximum: 32 })), ratio: Schema.Finite.check(Schema.isBetween({ minimum: 1.05, maximum: 1.5 })) },
        ({ size, ratio }) => {
            const steps = TypeScale.make({ ...BASE, progression: { _tag: 'Static', size, ratio }, range: { negative: 2, positive: 3 } }).steps();
            assert.strictEqual(steps.length, 6);
            steps.forEach(({ size: stepSize, clamp, leading, tracking, violation }) => {
                assert.isTrue(Number.isFinite(stepSize.min) && stepSize.min === stepSize.max && Option.isNone(violation));
                [clamp, leading.clamp, tracking.clamp].forEach((token) => {
                    assert.notStrictEqual(token, '-0rem');
                    assert.match(token, REM_PATTERN);
                });
            });
        },
        { arbitrary: { seed: 42, runs: 25 } },
    );
});
