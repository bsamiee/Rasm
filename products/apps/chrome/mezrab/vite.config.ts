import { checks } from '@rasm/vite/checks';
import { chromeExtension } from '@rasm/vite/chrome-extension';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [checks(), chromeExtension()] });
