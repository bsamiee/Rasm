import { readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import process from 'node:process';
import { defineConfig, type PlaywrightTestConfig, type PlaywrightWorkerOptions, type Project } from '@playwright/test';
import { Schema } from 'effect';
import { searchForWorkspaceRoot } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeManifest = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString })));

const playwrightConfig = (folder: string, { engines = [], media, ...overrides }: PlaywrightTestConfig & { readonly engines?: readonly Exclude<PlaywrightWorkerOptions['browserName'], 'chromium'>[]; readonly media?: Project['use'] } = {}) => {
    const output = process.env['PLAYWRIGHT_OUTPUT_DIR'] ?? resolve(searchForWorkspaceRoot(folder), process.env['ARTIFACTS_DIR'] ?? '.artifacts', 'playwright', decodeManifest(readFileSync(join(folder, 'package.json'), 'utf-8')).name);
    const testMatch = '**/*.spec.ts';
    return defineConfig(
        {
            expect: { timeout: 30_000 },
            failOnFlakyTests: true,
            forbidOnly: true,
            fullyParallel: true,
            outputDir: join(output, 'test-results'),
            projects: [
                { name: 'chromium', testMatch },
                ...engines.map((browserName) => ({ name: browserName, testMatch, grep: /@engines/v, use: { browserName, launchOptions: { firefoxUserPrefs: { 'privacy.bounceTrackingProtection.mode': 0 } } } })),
                ...(media === undefined ? [] : [{ name: 'media', testMatch: '**/*.media.ts', outputDir: join(output, 'media'), use: { colorScheme: 'light' as const, locale: 'en-US', timezoneId: 'UTC', screenshot: 'off' as const, ...media } }]),
            ],
            reporter: [['failures'], ['html', { open: 'never', onlyFailures: true, outputFolder: join(output, 'html') }]],
            timeout: 120_000,
            updateSnapshots: 'none',
            use: { screenshot: 'only-on-failure' },
        },
        overrides,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { playwrightConfig };
