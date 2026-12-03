import { defineConfig } from '@playwright/test';
import { config } from '@rasm/testing/playwright';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(config(import.meta.dirname), { projects: [{ name: 'media', use: { deviceScaleFactor: 1.25, viewport: { width: 1024, height: 640 } } }] });
