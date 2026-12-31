import { MotionScheme } from '@rasm/web-motion/scheme';
import { Transition } from '@rasm/web-motion/transition';
import { Theme } from '@rasm/web-ui/theme';
import manifest from '#/package.json' with { type: 'json' };

// --- [COMPOSITION] ---------------------------------------------------------------------

export default Theme.of({
    color: { tones: { accent: manifest.config.brand }, variant: { _tag: 'Tonal', source: manifest.config.brand } },
    material: { blur: 28, veil: ['neutral-text', 'muted'] },
    motion: MotionScheme.make({
        transitions: {
            effects: Transition.linear('160 millis', [
                { offset: 0.44, value: 0 },
                { offset: 0.72, value: 0.5 },
            ]),
            'effects-fast': Transition.ease('140 millis', 'easeIn'),
            spatial: Transition.bezier('220 millis', [0.2, 0.8, 0.2, 1]),
        },
    }),
    swatches: {
        'group-grey': 'oklch(66% 0.015 260deg)',
        'group-blue': 'oklch(65% 0.18 255deg)',
        'group-red': 'oklch(63% 0.21 25deg)',
        'group-yellow': 'oklch(82% 0.16 88deg)',
        'group-green': 'oklch(70% 0.17 152deg)',
        'group-pink': 'oklch(72% 0.19 350deg)',
        'group-purple': 'oklch(68% 0.17 295deg)',
        'group-cyan': 'oklch(74% 0.126 205deg)',
        'group-orange': 'oklch(72% 0.18 52deg)',
    },
    elevation: { shadows: { frame: [{ y: 20, blur: 54, spread: -8, color: 'shadow-key' }], card: [{ y: 4, blur: 14, color: 'shadow-key' }], selection: [{ y: 10, blur: 26, color: 'accent-tint-pressed' }] } },
    metrics: {
        'frame-max-inline-size': '1040px',
        'frame-gutter': '16px',
        'frame-radius': '28px',
        'frame-position': '38%',
        'card-block-size': '140px',
        'card-radius': '16px',
        'strip-padding': '12px',
        'search-block-size': '44px',
        'popup-inline-size': '440px',
        'popup-max-block-size': '600px',
        'caption-padding': '10px',
        'caption-blur': '8px',
        'preview-inline-size': '60px',
        'preview-block-size': '38px',
        'indicator-inline-size': '88px',
        'indicator-block-size': '14px',
        'actions-max-block-size': '220px',
        'badge-size': '22px',
        'icon-small': '10px',
        'icon-medium': '12px',
        'icon-large': '16px',
        'space-icons': '4px',
        'space-label': '6px',
        'space-control': '8px',
        'space-row': '10px',
        'space-panel': '16px',
        'text-caption': '0.625rem',
        'text-key': '0.6875rem',
        'text-title': '0.75rem',
        'text-query': '0.8125rem',
    },
    text: { label: { step: -1 } },
});
