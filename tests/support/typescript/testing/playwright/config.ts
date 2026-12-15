import { join } from 'node:path';
import process from 'node:process';
import { defineConfig, type Project } from '@playwright/test';

// --- [COMPOSITION] ---------------------------------------------------------------------

const PlaywrightConfig = {
    base: defineConfig({
        reporter: [['html', { open: 'never' }], ...(process.env['GITHUB_ACTIONS'] === 'true' ? [['list'] as const, ['github'] as const] : [])],
        timeout: 60_000,
        forbidOnly: true,
        failOnFlakyTests: true,
        updateSnapshots: 'none',
        use: { trace: 'retain-on-failure', screenshot: 'only-on-failure' },
        projects: [{ name: 'test', testMatch: '**/*.spec.ts' }],
    }),
    media: (use: Project['use']): Project => ({
        name: 'media',
        testMatch: '**/*.media.ts',
        ...(process.env['PLAYWRIGHT_OUTPUT_DIR'] !== undefined && { outputDir: join(process.env['PLAYWRIGHT_OUTPUT_DIR'], 'media') }),
        use: { colorScheme: 'light', locale: 'en-US', timezoneId: 'UTC', trace: 'off', screenshot: 'off', ...use },
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PlaywrightConfig };
