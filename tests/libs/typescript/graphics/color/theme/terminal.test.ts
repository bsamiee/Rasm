import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ColorTerminal } from '@rasm/color/theme/terminal';
import { spaces } from 'colorjs.io/fn';
import { Result, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(ColorTerminal, () => {
    it.each([
        { name: 'bright red of 16 colors', terminal: { depth: 4 }, hex: '#ff0000', index: 9 },
        { name: 'cube red of 256 colors', terminal: { depth: 8 }, hex: '#ff0000', index: 196 },
        { name: 'a color its terminal reports at 0', terminal: { depth: 4, reported: ['#112233'] }, hex: '#112233', index: 0 },
        { name: 'a system color once its terminal reports it', terminal: { depth: 8, reported: [null, '#cd0000'] }, hex: '#cd0000', index: 1 },
    ] as const)('shows $hex as $name', ({ terminal, hex, index }) => {
        const color = Result.getOrThrow(Color.parse(hex));
        assert.deepStrictEqual(Schema.decodeSync(ColorTerminal)(terminal).quantize(color), ColorTerminal.Code.cases.Indexed.make({ index, color }));
    });

    it('passes a system color by for the nearest of the cube until its terminal reports it', () => {
        const nearest = Color.of(spaces.sRGB, [215 / 255, 0, 0]);
        assert.deepStrictEqual(Schema.decodeSync(ColorTerminal)({ depth: 8 }).quantize(Color.of(spaces.sRGB, [205 / 255, 0, 0])), ColorTerminal.Code.cases.Indexed.make({ index: 160, color: nearest }));
    });

    it('sends a color whole to a 24-bit terminal', () => {
        const color = Color.of(spaces.sRGB, [0.2, 0.4, 0.6]);
        assert.deepStrictEqual(Schema.decodeSync(ColorTerminal)({ depth: 24 }).quantize(color), ColorTerminal.Code.cases.Direct.make({ color }));
    });

    it.each([4, 8, 24] as const)('keeps text readable over its background at %i bits', (depth) => {
        const background = Color.of(spaces.sRGB, [1, 1, 1]);
        const source = Color.of(spaces.sRGB, [0.9, 0.88, 0.86], 0.6);
        const terminal = Schema.decodeSync(ColorTerminal)({ depth });
        const requirement = { WCAG21: 4.5 };
        assert.isBelow(terminal.quantize(source).color.contrast(background), requirement.WCAG21);
        assert.isAtLeast(terminal.quantize(source, { background, requirement }).color.contrast(background), requirement.WCAG21);
    });
});
