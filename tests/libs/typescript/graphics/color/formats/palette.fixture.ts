import { Color } from '@rasm/color/color';
import { Palette } from '@rasm/color/theme/palette';
import { spaces } from 'colorjs.io/fn';

// --- [FIXTURES] ------------------------------------------------------------------------

const studio = Palette.make({
    name: 'Studio',
    groups: [
        Palette.Group.make({
            name: 'Brand — فارسی 🎨',
            swatches: [Palette.Swatch.make({ name: 'Primary 红', value: { _tag: 'Color', color: Color.of(spaces.sRGB, [0.75, 0.25, 0.5]) }, kind: 'global' }), Palette.Swatch.make({ name: 'Warm 太陽', value: { _tag: 'Color', color: Color.of(spaces.Lab, [62.5, 34.25, -21.5]) }, kind: 'spot' })],
        }),
        Palette.Group.make({ name: 'Print', swatches: [Palette.Swatch.make({ name: 'Process Cyan', value: { _tag: 'Cmyk', c: 0.75, m: 0.125, y: 0, k: 0.25 } }), Palette.Swatch.make({ name: 'Neutral', value: { _tag: 'Gray', gray: 0.5 } })] }),
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { studio };
