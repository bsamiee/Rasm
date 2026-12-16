import { defineConfig } from '@playwright/test';
import { PlaywrightConfig } from '@rasm/testing/playwright/config';

// --- [EXPORTS] -------------------------------------------------------------------------

export default defineConfig(PlaywrightConfig.base, { projects: [{ name: 'gecko', testMatch: '**/*.spec.ts', grep: /@gecko/v, use: { browserName: 'firefox' } }] });
