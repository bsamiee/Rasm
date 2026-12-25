import { cloudflareConfig } from '@rasm/web-hosting/cloudflare/config.node';
import { hosting } from '#/drawing/hosting';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default cloudflareConfig(hosting, { compatibilityDate: '2026-11-27', entrypoint: './server/main.worker.ts', assets: { runWorkerFirst: ['/'] } });
