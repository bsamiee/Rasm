import { App } from '@rasm/web-hosting/app';

// --- [COMPOSITION] ---------------------------------------------------------------------

const hosting = App.make({ name: 'drawings', env: { NOTES: App.Binding.Kv(), EXPORTS: App.Binding.Workflow(), DOWNLOADS: App.Binding.RateLimit({ limit: 1, period: 60 }) }, access: { allowedEmails: ['owner@example.com'] }, schedules: { archive: '0 3 * * 1' } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { hosting };
