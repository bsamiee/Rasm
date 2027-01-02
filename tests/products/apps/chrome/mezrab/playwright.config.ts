import { playwrightConfig } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default playwrightConfig(import.meta.dirname, { media: { deviceScaleFactor: 2 }, use: { contextOptions: { permissions: ['clipboard-read'] }, launchOptions: { args: ['--disable-blink-features=WebShare'] } } });
