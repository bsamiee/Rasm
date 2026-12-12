import { ColorScheme } from '@rasm/color/theme/scheme';
import { TypeScale } from '@rasm/typography/scale';
import { Theme } from '@rasm/web-ui/theme';
import { Duration } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const theme = Theme.make({
    color: ColorScheme.default,
    type: TypeScale.make({
        progression: { _tag: 'Fluid', width: { min: 320, max: 1440 }, size: { min: 16, max: 18 }, ratio: { min: 1.2, max: 1.25 }, relativeTo: 'viewport-width' },
        range: { negative: 2, positive: 5 },
        leading: [
            { size: 11, ratio: 1.5 },
            { size: 55, ratio: 1.1 },
        ],
        tracking: [
            { size: 11, em: 0 },
            { size: 55, em: -0.02 },
        ],
    }),
    fonts: { body: { families: ['system-ui', 'sans-serif'] }, heading: { families: ['system-ui', 'sans-serif'] }, code: { families: ['ui-monospace', 'SFMono-Regular', 'Consolas', 'monospace'] } },
    space: { ratio: 1.5, steps: { negative: 3, positive: 3 } },
    radius: 0,
    motion: { base: Duration.millis(50), ratio: 1.5, steps: 4, bounce: 0.2 },
    elevation: { levels: 3, ratio: 2, strength: 0.125 },
    layers: ['raised', 'sticky'],
    containers: { measure: 66, columns: 3 },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default theme;
