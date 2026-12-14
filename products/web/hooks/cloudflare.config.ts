import { cloudflareConfig } from '@rasm/web-hosting/cloudflare/worker-config.node';
import hosting from '#/hosting.config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default cloudflareConfig(hosting, {
    compatibilityDate: '2026-11-27',
    entrypoint: './server/main.worker.ts',
    observability: { enabled: true, traces: { enabled: true } },
    domains: ['hooks.parametric-arsenal.cloud'],
    workersDev: true,
});
