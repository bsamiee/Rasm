import { extensionVite } from '@rasm/web-extension/vite.node';
import { Theme } from '@rasm/web-ui/theme';
import { uiVite } from '@rasm/web-ui/vite.node';
import { defineConfig } from 'vite';
import manifest from '#/package.json' with { type: 'json' };

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [extensionVite({ plugins: () => [uiVite(Theme.of({ color: { tones: { accent: manifest.config.brand }, variant: { _tag: 'Tonal' } }, radius: { control: 0.5, popup: 0.75, surface: 1 } }))] })] });
