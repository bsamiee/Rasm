import { MotionScheme } from '@rasm/web-motion/scheme';
import { Transition } from '@rasm/web-motion/transition';
import { Theme } from '@rasm/web-ui/theme';
import manifest from '#/package.json' with { type: 'json' };

// --- [COMPOSITION] ---------------------------------------------------------------------

export default Theme.of({
    color: { tones: { accent: manifest.config.brand }, variant: { _tag: 'Tonal' } },
    material: { blur: 32, saturate: 1.8 },
    motion: MotionScheme.make({ transitions: { spatial: Transition.ease('150 millis', 'easeOut'), 'spatial-fast': Transition.ease('100 millis', 'easeIn') } }),
    type: { progression: { _tag: 'Static', size: 15, ratio: 1.2 } },
    sizes: { m: { height: 2.625, inline: 0.75, gap: 0.75 }, s: { gap: 0.5 } },
    radius: { control: 0.5, popup: 0.875, surface: 1.25 },
    elevation: {
        shadows: {
            frame: [
                { y: 22, blur: 56, spread: -10, color: 'shadow-key' },
                { y: 6, blur: 22, color: 'shadow-ambient' },
            ],
        },
    },
    metrics: { 'frame-max-inline-size': '700px', 'frame-max-block-size': '28rem', 'frame-gutter': '16px', 'frame-radius': '22px', 'frame-smoothing': 1.5, 'frame-travel': '4px', 'scrim-strength': '42%', 'glow-start': '24%', 'glow-end': '17%' },
    text: {
        'CommandPalette-field': { step: 2 },
        'CommandPalette-fieldLeading': { step: 2, color: 'secondary' },
        'CommandPalette-leading': { color: 'secondary' },
        'CommandPalette-sectionLabel': { step: -1, weight: 600, color: 'muted' },
        'CommandPalette-option': { weight: 500 },
        'CommandPalette-description': { weight: 400, color: 'muted' },
    },
    parts: {
        'CommandPalette-header': { gap: 'xs', paddingBlock: 's', paddingInline: 'm' },
        'CommandPalette-field': { tone: 'accent' },
        'CommandPalette-list': { paddingBlock: 'xs', paddingInline: 'xs' },
        'CommandPalette-sectionLabel': { paddingBlock: '2xs' },
        'CommandPalette-option': { tone: 'accent' },
        'CommandPalette-footer': { paddingBlock: '2xs', paddingInline: 'xs' },
        'CommandPalette-selectButton': { tone: 'accent' },
    },
});
