import { playwrightConfig } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default playwrightConfig({ use: { contextOptions: { permissions: ['clipboard-read'] } } }, { deviceScaleFactor: 1.25, viewport: { width: 1024, height: 640 } });
