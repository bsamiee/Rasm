import { join } from 'node:path';
import process from 'node:process';
import { defineConfig, type PlaywrightTestConfig, type Project } from '@playwright/test';

// --- [COMPOSITION] ---------------------------------------------------------------------

const playwrightConfig = (overrides: PlaywrightTestConfig, media?: Project['use']) =>
    defineConfig(
        {
            reporter: [['html', { open: 'never' }], ...(process.env['GITHUB_ACTIONS'] === 'true' ? [['list'] as const, ['github'] as const] : [])],
            timeout: 60_000,
            forbidOnly: true,
            failOnFlakyTests: true,
            updateSnapshots: 'none',
            use: { trace: 'retain-on-failure', screenshot: 'only-on-failure' },
            projects: [
                { name: 'test', testMatch: '**/*.spec.ts' },
                ...(media === undefined
                    ? []
                    : [
                          {
                              name: 'media',
                              testMatch: '**/*.media.ts',
                              ...(process.env['PLAYWRIGHT_OUTPUT_DIR'] !== undefined && { outputDir: join(process.env['PLAYWRIGHT_OUTPUT_DIR'], 'media') }),
                              use: { colorScheme: 'light' as const, locale: 'en-US', timezoneId: 'UTC', trace: 'off' as const, screenshot: 'off' as const, ...media },
                          },
                      ]),
            ],
        },
        overrides,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { playwrightConfig };
