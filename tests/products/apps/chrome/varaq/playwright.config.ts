import { playwrightConfig } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default playwrightConfig(import.meta.dirname, { media: { deviceScaleFactor: 1.25, viewport: { width: 1024, height: 640 } }, use: { contextOptions: { permissions: ['clipboard-read'] } } });
