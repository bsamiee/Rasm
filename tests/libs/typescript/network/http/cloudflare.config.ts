import { defineConfig, defineWorker } from '@cloudflare/config/public';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ worker: defineWorker({ name: 'http', compatibilityDate: '2026-10-01' }) });
