import { WebApp } from '@rasm/web-hosting/app';

// --- [COMPOSITION] ---------------------------------------------------------------------

const hosting = WebApp.make({
    name: 'hooks',
    env: { POSTGRES_URL: WebApp.Binding.Postgres(), TAILSCALE_WEBHOOK_SECRET: WebApp.Binding.Secret() },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default hosting;
