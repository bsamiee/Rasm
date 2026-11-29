import { checks } from '@rasm/vite/checks';
import { nodeBundle } from '@rasm/web-hosting/bundle';
import { defineConfig } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [checks(), nodeBundle('./server/main.ts')] });
