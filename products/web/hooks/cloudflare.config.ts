import { cloudflareConfig } from '@rasm/web-hosting/cloudflare/worker-config.node';
import hosting from '#/hosting.config';
import manifest from '#/package.json' with { type: 'json' };

// --- [COMPOSITION] ---------------------------------------------------------------------

export default cloudflareConfig(hosting, { compatibilityDate: '2026-11-27', entrypoint: './server/main.worker.ts', observability: { enabled: true, traces: { enabled: true } }, domains: [new URL(manifest.homepage).hostname], workersDev: true });
