import { env } from 'node:process';
import { defineConfig } from '@playwright/test';
import { Duration } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const config = defineConfig({
    reporter: [['html', { open: 'never' }], ...(env['GITHUB_ACTIONS'] === 'true' ? [['list'] as const, ['github'] as const] : [])],
    timeout: Duration.toMillis(Duration.seconds(60)),
    use: { trace: 'retain-on-failure', screenshot: 'only-on-failure' },
    projects: [{ name: 'test', testMatch: '**/*.spec.ts' }],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { config };
