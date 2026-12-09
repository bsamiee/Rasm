import { defineConfig } from '@playwright/test';
import { config } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(config(import.meta.dirname), { use: { contextOptions: { permissions: ['clipboard-read'] } } });
