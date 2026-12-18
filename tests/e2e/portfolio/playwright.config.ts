import { playwrightConfig } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default playwrightConfig({ projects: [{ name: 'gecko', testMatch: '**/*.spec.ts', grep: /@gecko/v, use: { browserName: 'firefox' } }] });
