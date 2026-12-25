import { MotionScheme } from '@rasm/web-motion/scheme';
import { Theme } from '@rasm/web-ui/theme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const theme = Theme.of({ fonts: { code: { families: ['ui-monospace', 'SFMono-Regular', 'Consolas', 'monospace'] } }, radius: { control: 0, popup: 0, surface: 0 }, motion: MotionScheme.scaled({ visualDuration: '75 millis', ratio: 1.5, bounce: 0.2 }), measure: 66, material: { backdrops: ['black', 'white'] } });

// --- [TYPES] ---------------------------------------------------------------------------

declare module '@rasm/web-ui/theme' {
    interface Theme {
        readonly 'site:@rasm/portfolio'?: typeof theme;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export default theme;
