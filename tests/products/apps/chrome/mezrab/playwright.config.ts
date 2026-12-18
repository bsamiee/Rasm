import { playwrightConfig } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default playwrightConfig({ use: { contextOptions: { permissions: ['clipboard-read'] } } }, { deviceScaleFactor: 2 });
