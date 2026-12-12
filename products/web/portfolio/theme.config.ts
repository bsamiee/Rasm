import { Color } from '@rasm/color/color';
import { Theme } from '@rasm/web-ui/theme';
import { Duration } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const theme = Theme.make({
    fonts: { body: { families: ['system-ui', 'sans-serif'] }, heading: { families: ['system-ui', 'sans-serif'] }, code: { families: ['ui-monospace', 'SFMono-Regular', 'Consolas', 'monospace'] } },
    radius: 0,
    motion: { base: Duration.millis(50), ratio: 1.5, steps: 4, bounce: 0.2 },
    containers: { measure: 66, columns: 3 },
    material: {
        backdrops: [Color.of(Color.gamuts.sRGB.space, [0, 0, 0]), Color.of(Color.gamuts.sRGB.space, [1, 1, 1])],
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default theme;
