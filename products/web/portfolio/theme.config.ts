import { ColorScheme } from '@rasm/color/scheme';
import { TypeScale } from '@rasm/typography/scale';
import { Theme } from '@rasm/web-ui/theme';
import { Duration } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const theme = Theme.make({
    color: ColorScheme.default,
    type: TypeScale.make({ width: { min: 320, max: 1440 }, size: { min: 16, max: 18 }, ratio: { min: 1.2, max: 1.25 }, range: { negative: 2, positive: 5 }, relativeTo: 'viewport-width', leading: { smallest: 1.5, largest: 1.1 }, tracking: { smallest: 0, largest: -0.02 } }),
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
