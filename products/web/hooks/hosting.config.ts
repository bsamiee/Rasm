import { WebApp } from '@rasm/web-hosting/app';
import { ByteSize } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const hosting = new WebApp({
    name: 'hooks',
    env: { POSTGRES_URL: WebApp.Binding.postgres(), TAILSCALE_WEBHOOK_SECRET: WebApp.Binding.secret() },
    allowed: [],
    targets: [],
    limits: { cpus: 1, memory: ByteSize.mebibytes(512) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default hosting;
