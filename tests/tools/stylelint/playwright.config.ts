import type { PlaywrightTestConfig } from '@playwright/test';
import { playwrightConfig } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default playwrightConfig(import.meta.dirname) satisfies PlaywrightTestConfig;
