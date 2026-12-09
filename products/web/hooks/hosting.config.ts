import { App } from '@rasm/web-hosting/app';

// --- [COMPOSITION] ---------------------------------------------------------------------

const hosting = App.make({
    name: 'hooks',
    env: { POSTGRES_URL: App.Binding.Postgres(), TAILSCALE_WEBHOOK_SECRET: App.Binding.Secret() },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default hosting;
