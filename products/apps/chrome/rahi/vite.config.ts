import { extensionVite } from '@rasm/web-extension/vite.node';
import { Theme } from '@rasm/web-ui/theme';
import { uiVite } from '@rasm/web-ui/vite.node';
import { defineConfig } from 'vite';
import manifest from '#/package.json' with { type: 'json' };

// --- [COMPOSITION] ---------------------------------------------------------------------

const theme = Theme.of({
    color: { tones: { accent: manifest.config.brand }, variant: { _tag: 'Tonal' } },
    material: { backdrops: ['#000000', '#ffffff'], blur: 32, saturate: 1.8 },
    type: { ...Theme.of({}).type, progression: { _tag: 'Static', size: 15, ratio: 1.2 } },
    sizes: { m: { height: 2.625, inline: 0.75, gap: 0.75 }, s: { gap: 0.5 } },
    radius: { control: 0.5, popup: 0.875, surface: 1.25 },
    text: { 'CommandPalette-sectionLabel': { step: -1, weight: 600, color: 'muted' }, 'CommandPalette-option': { weight: 500 }, 'CommandPalette-description': { weight: 400 } },
    parts: { 'CommandPalette-option': { tone: 'accent' }, 'CommandPalette-selectButton': { tone: 'accent' } },
});

export default defineConfig({ plugins: [extensionVite({ plugins: () => [uiVite(theme)] })] });
