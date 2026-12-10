import { join } from 'node:path';
import { defineConfig } from '@playwright/test';
import { config } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(config(import.meta.dirname), {
    use: { contextOptions: { permissions: ['clipboard-read'] } },
    projects: [
        { name: 'test', testMatch: '**/*.spec.ts' },
        {
            name: 'media',
            testMatch: '**/*.media.ts',
            outputDir: join(import.meta.dirname, '../../../../../.artifacts/playwright/@rasm/test-mezrab/media'),
            use: { deviceScaleFactor: 2, colorScheme: 'light', locale: 'en-US', timezoneId: 'UTC', trace: 'off', screenshot: 'off' },
        },
    ],
});
