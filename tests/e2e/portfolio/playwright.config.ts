import { playwrightConfig } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default playwrightConfig({ engines: ['firefox', 'webkit'] });
