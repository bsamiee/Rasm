import { defineConfig } from '@playwright/test';
import { PlaywrightConfig } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(PlaywrightConfig.base, { projects: [{ name: 'gecko', testMatch: '**/*.spec.ts', grep: /@gecko/v, use: { browserName: 'firefox' } }] });
