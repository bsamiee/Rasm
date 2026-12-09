import { defineConfig } from '@playwright/test';
import { config } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(config(import.meta.dirname), { projects: [{ name: 'media', use: { deviceScaleFactor: 1.25, viewport: { width: 1024, height: 640 } } }] });
