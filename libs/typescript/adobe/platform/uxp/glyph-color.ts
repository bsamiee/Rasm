import { Color } from '@rasm/color/color';
import { spaces } from 'colorjs.io/fn';
import { UxpManifest } from '#/manifest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const glyphColor = (app: UxpManifest['host']['app'], theme: typeof UxpManifest.Theme.Type): Color => {
    const channel = UxpManifest.themes[theme] === 'light' ? 0 : 1;
    return Color.of(spaces.sRGB, [channel, channel, channel], UxpManifest.hosts[app].opacity);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { glyphColor };
