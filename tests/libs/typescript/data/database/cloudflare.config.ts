import { bindings, defineConfig, defineWorker, exports } from '@cloudflare/config/public';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    worker: defineWorker({ name: 'database', entrypoint: './durable-object.workerd.ts', compatibilityDate: '2026-11-27', exports: { DatabaseObject: exports.durableObject({ storage: 'sqlite' }) }, env: { DB: bindings.d1(), DO: bindings.durableObject({ worker: 'database', exportName: 'DatabaseObject' }) } }),
});
