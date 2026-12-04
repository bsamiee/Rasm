import { bindings, defineConfig, defineWorker, exports as workerExports } from 'cf/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    worker: defineWorker({
        name: 'database',
        entrypoint: './do.worker.ts',
        compatibilityDate: '2026-10-01',
        exports: { DatabaseObject: workerExports.durableObject({ storage: 'sqlite' }) },
        env: { DB: bindings.d1(), DO: bindings.durableObject({ worker: 'database', exportName: 'DatabaseObject' }) },
    }),
});
