import { App } from '@rasm/web-hosting/app';

// --- [COMPOSITION] ---------------------------------------------------------------------

const hosting = App.make({ name: 'hooks', env: { QUEUE: App.Binding.Queue(), TAILSCALE_WEBHOOK_SECRET: App.Binding.Webhook({ path: '/tailscale' }) }, schedules: { drain: '* * * * *' }, domains: ['hooks.parametric-arsenal.cloud'] });

// --- [EXPORTS] -------------------------------------------------------------------------

export default hosting;
