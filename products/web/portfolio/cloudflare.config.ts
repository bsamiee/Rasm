import { cloudflareConfig } from '@rasm/web-hosting/cloudflare/config';
import hosting from '#/hosting.config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default cloudflareConfig(hosting, {
    compatibilityDate: '2026-11-27',
    entrypoint: './server/main.ts',
    observability: { enabled: true, traces: { enabled: true } },
    assets: { runWorkerFirst: ['/'] },
});
