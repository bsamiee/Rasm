import { join } from 'node:path';
import { env } from 'node:process';
import { defineConfig, type Project } from '@playwright/test';
import { Duration } from 'effect';
import { Suite } from '#/suite';

// --- [COMPOSITION] ---------------------------------------------------------------------

const PlaywrightConfig = {
    base: defineConfig({
        reporter: [['html', { open: 'never' }], ...(env['GITHUB_ACTIONS'] === 'true' ? [['list'] as const, ['github'] as const] : [])],
        timeout: Duration.toMillis(Duration.seconds(60)),
        use: { trace: 'retain-on-failure', screenshot: 'only-on-failure' },
        projects: [{ name: 'test', testMatch: '**/*.spec.ts' }],
    }),
    media: (folder: string, use: Project['use']): Project => ({
        name: 'media',
        testMatch: '**/*.media.ts',
        outputDir: join(Suite.locate(folder).output('playwright'), 'media'),
        use: { colorScheme: 'light', locale: 'en-US', timezoneId: 'UTC', trace: 'off', screenshot: 'off', ...use },
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PlaywrightConfig };
