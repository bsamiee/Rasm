import { bindings, defineConfig, defineWorker } from '@cloudflare/config/public';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ worker: defineWorker({ name: 'object-storage', compatibilityDate: '2026-11-27', env: { BUCKET: bindings.r2() } }) });
