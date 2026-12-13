import { App } from '@rasm/web-hosting/app';

// --- [COMPOSITION] ---------------------------------------------------------------------

const hosting = App.make({
    name: 'hooks',
    env: { DB: App.Binding.Sqlite(), TAILSCALE_WEBHOOK_SECRET: App.Binding.Secret() },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default hosting;
