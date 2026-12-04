import { checks } from '@rasm/vite/checks';
import { nodeBundle } from '@rasm/web-hosting/vite/node';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [checks(), nodeBundle('./server/main.ts')] });
