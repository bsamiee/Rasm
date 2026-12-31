import { MotionScheme } from '@rasm/web-motion/scheme';
import { Transition } from '@rasm/web-motion/transition';
import { Theme } from '@rasm/web-ui/theme';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default Theme.of({
    color: { canvas: { dark: '#171526' }, tones: { accent: '#E7DEFF' }, variant: { _tag: 'Tonal' } },
    material: { blur: 24, saturate: 0.8, veil: ['neutral-text', 'secondary'] },
    motion: MotionScheme.make({ transitions: { spatial: Transition.ease('150 millis', 'easeOut'), 'spatial-fast': Transition.ease('100 millis', 'easeIn') } }),
    type: { progression: { _tag: 'Static', size: 15, ratio: 1.2 } },
    sizes: { m: { height: 2.625, inline: 0.75, gap: 0.75 }, s: { gap: 0.5 } },
    radius: { control: 0.5, popup: 0.75, surface: 1 },
    elevation: {
        shadows: {
            frame: [
                { y: 18, blur: 48, spread: -12, color: 'scrim' },
                { y: 4, blur: 16, spread: -5, color: 'scrim' },
            ],
        },
    },
    metrics: { 'frame-max-inline-size': '700px', 'frame-max-block-size': '28em', 'frame-gutter': '16px', 'scrim-strength': '16%', 'tint-strength': '12%', 'backdrop-contrast': '78%' },
    text: {
        'CommandPalette-field': { step: 2 },
        'CommandPalette-fieldLeading': { step: 2, color: 'secondary' },
        'CommandPalette-leading': { color: 'secondary' },
        'CommandPalette-sectionLabel': { step: -1, weight: 500, color: 'secondary' },
        'CommandPalette-option': { weight: 500 },
        'CommandPalette-description': { weight: 400, color: 'secondary' },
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
