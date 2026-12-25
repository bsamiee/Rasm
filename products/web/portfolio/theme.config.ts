import { Color } from '@rasm/color/color';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Theme } from '@rasm/web-ui/theme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const theme = Theme.make({
    fonts: { body: { families: ['system-ui', 'sans-serif'] }, heading: { families: ['system-ui', 'sans-serif'] }, code: { families: ['ui-monospace', 'SFMono-Regular', 'Consolas', 'monospace'] } },
    radius: 0,
    motion: MotionScheme.scaled({ visualDuration: '75 millis', ratio: 1.5, bounce: 0.2 }),
    containers: { measure: 66, columns: 3 },
    material: { backdrops: [Color.of(Color.gamuts.sRGB.space, [0, 0, 0]), Color.of(Color.gamuts.sRGB.space, [1, 1, 1])] },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default theme;
