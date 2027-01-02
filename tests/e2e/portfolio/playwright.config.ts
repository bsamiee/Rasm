import { playwrightConfig } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default playwrightConfig(import.meta.dirname, { engines: ['firefox', 'webkit'] });
