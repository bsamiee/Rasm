import { bindings, defineConfig, defineWorker } from '@cloudflare/config/public';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ worker: defineWorker({ name: 'object-storage', compatibilityDate: '2026-10-01', compatibilityFlags: ['enable_request_signal'], env: { BUCKET: bindings.r2() } }) });
