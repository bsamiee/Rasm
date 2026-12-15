import { defineConfig } from '@playwright/test';
import { PlaywrightConfig } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(PlaywrightConfig.base, {
    use: { contextOptions: { permissions: ['clipboard-read'] } },
    projects: [PlaywrightConfig.media(import.meta.dirname, { deviceScaleFactor: 2 })],
});
