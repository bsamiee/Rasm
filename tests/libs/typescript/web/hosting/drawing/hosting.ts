import { App } from '@rasm/web-hosting/app';

// --- [COMPOSITION] ---------------------------------------------------------------------

const hosting = App.make({ name: 'drawings', env: { NOTES: App.Binding.Kv(), EXPORTS: App.Binding.Workflow() } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { hosting };
