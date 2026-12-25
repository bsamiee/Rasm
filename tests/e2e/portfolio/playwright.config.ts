import { playwrightConfig } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default playwrightConfig({ engines: ['firefox', 'webkit'], projects: [{ name: 'webkit-navigation', testMatch: '**/*.spec.ts', grep: /@webkit/v, use: { browserName: 'webkit' } }] });
