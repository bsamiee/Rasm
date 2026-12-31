import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Box } from '@rasm/vector/primitives/box';
import { Length } from '@rasm/vector/primitives/length';
import { Option, Result, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const FRAME = Option.some(Box.make({ x: 0, y: 0, width: 200, height: 100 }));
const HALF = Option.some(Length.Percentage.make({ value: 50 }));

const pixels = (value: number) => Option.some(Length.of(value, 'px'));

// --- [TESTS] ---------------------------------------------------------------------------

describe(Length, () => {
    it.each([
        { css: '1in', unit: 'px', value: 96 },
        { css: '1IN', unit: 'px', value: 96 },
        { css: '72pt', unit: 'in', value: 1 },
        { css: '6pc', unit: 'px', value: 96 },
        { css: '2.54cm', unit: 'in', value: 1 },
        { css: '25.4mm', unit: 'in', value: 1 },
        { css: '40q', unit: 'cm', value: 1 },
        { css: '12', unit: 'px', value: 12 },
    ] as const)('reads $css as $value $unit', ({ css, unit, value }) => {
        const length = Schema.decodeSync(Length.Css)(css);
        assertInstanceOf(length, Length);
        assert.closeTo(length.to(unit), value, 1e-9);
    });

    it('reads a fractional percentage and removes its leading sign and whitespace when writing it', () => {
        const length = Length.Percentage.make({ value: 12.5 });
        assert.deepStrictEqual(Schema.decodeSync(Length.Css)(' +12.5% '), length);
        assert.strictEqual(Schema.encodeSync(Length.Css)(length), '12.5%');
    });

    it.each(['12em', '50vw', '1.px', ''])('refuses "%s" by its text, as it needs more than its own value', (text) => {
        assert.include(Result.getOrThrow(Result.flip(Schema.decodeResult(Length.Css)(text))).message, 'CSS absolute length or percentage');
    });

    it.each([
        { given: 'both sides', width: Option.some(Length.of(1, 'in')), height: pixels(48), viewBox: Option.none(), size: Option.some({ width: 96, height: 48 }) },
        { given: 'a width and the ratio of a viewBox', width: pixels(50), height: Option.none(), viewBox: FRAME, size: Option.some({ width: 50, height: 25 }) },
        { given: 'a percentage, so by the viewBox', width: HALF, height: Option.none(), viewBox: FRAME, size: Option.some({ width: 200, height: 100 }) },
        { given: 'a negative width, so by the viewBox', width: pixels(-10), height: Option.none(), viewBox: FRAME, size: Option.some({ width: 200, height: 100 }) },
        { given: 'a width alone as nothing', width: pixels(50), height: Option.none(), viewBox: Option.none(), size: Option.none() },
        { given: 'an empty viewBox as nothing', width: Option.none(), height: Option.none(), viewBox: Option.some(Box.zero), size: Option.none() },
    ])('sizes a drawing by $given', ({ width, height, viewBox, size }) => {
        assert.deepStrictEqual(Length.natural({ width, height, viewBox }), size);
    });
});
