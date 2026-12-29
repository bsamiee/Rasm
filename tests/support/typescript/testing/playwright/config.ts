import { join } from 'node:path';
import process from 'node:process';
import { defineConfig, type PlaywrightTestConfig, type PlaywrightWorkerOptions, type Project } from '@playwright/test';

// --- [OPERATIONS] ----------------------------------------------------------------------

const playwrightConfig = ({ engines = [], media, ...overrides }: PlaywrightTestConfig & { readonly engines?: readonly Exclude<PlaywrightWorkerOptions['browserName'], 'chromium'>[]; readonly media?: Project['use'] }) => {
    process.env['PW_CHROMIUM_ATTACH_TO_OTHER'] = '1';
    const testMatch = '**/*.spec.ts';
    return defineConfig(
        {
            expect: { timeout: 30_000 },
            failOnFlakyTests: true,
            forbidOnly: true,
            fullyParallel: true,
            projects: [
                { name: 'chromium', testMatch },
                ...engines.map((browserName) => ({ name: browserName, testMatch, grep: /@engines/v, use: { browserName, launchOptions: { firefoxUserPrefs: { 'privacy.bounceTrackingProtection.mode': 0 } } } })),
                ...(media === undefined
                    ? []
                    : [{ name: 'media', testMatch: '**/*.media.ts', ...(process.env['PLAYWRIGHT_OUTPUT_DIR'] !== undefined && { outputDir: join(process.env['PLAYWRIGHT_OUTPUT_DIR'], 'media') }), use: { colorScheme: 'light' as const, locale: 'en-US', timezoneId: 'UTC', screenshot: 'off' as const, ...media } }]),
            ],
            reporter: [['failures'], ['html', { open: 'never', onlyFailures: true }]],
            timeout: 120_000,
            updateSnapshots: 'none',
            use: { screenshot: 'only-on-failure' },
        },
        overrides,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { playwrightConfig };
