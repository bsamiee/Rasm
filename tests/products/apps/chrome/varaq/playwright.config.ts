import { join } from 'node:path';
import { defineConfig } from '@playwright/test';
import { config } from '@rasm/testing/playwright/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig(config(import.meta.dirname), {
    projects: [
        {
            name: 'media',
            testMatch: '**/*.media.ts',
            outputDir: join(import.meta.dirname, '../../../../../.artifacts/playwright/@rasm/test-varaq/media'),
            use: { deviceScaleFactor: 1.25, viewport: { width: 1024, height: 640 }, colorScheme: 'light', locale: 'en-US', timezoneId: 'UTC', trace: 'off', screenshot: 'off' },
        },
    ],
});
