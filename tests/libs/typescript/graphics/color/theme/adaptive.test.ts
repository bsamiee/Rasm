import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { AdaptiveColor } from '@rasm/color/theme/adaptive';
import { Result, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(AdaptiveColor, () => {
    it.each([
        { form: 'one color', input: '#336699', css: 'rgb(20% 40% 60%)' },
        { form: 'the same color twice', input: { light: '#336699', dark: Color.of(Color.gamuts.sRGB.space, [0.2, 0.4, 0.6]) }, css: 'rgb(20% 40% 60%)' },
        { form: 'a pair', input: { light: '#336699', dark: '#ffffff' }, css: 'light-dark(rgb(20% 40% 60%), rgb(100% 100% 100%))' },
        { form: 'a pair it made', input: AdaptiveColor.of(Color.black, Color.white), css: 'light-dark(rgb(0% 0% 0%), rgb(100% 100% 100%))' },
    ])('writes $form as the CSS both modes read', ({ input, css }) => {
        assert.strictEqual(Schema.decodeResult(AdaptiveColor.Input)(input).pipe(Result.getOrThrow).toCss(), css);
    });
});
