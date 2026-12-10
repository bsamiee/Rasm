import { defineConfig } from '@playwright/test';
import { Duration } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const config = (_home?: string) =>
    defineConfig({
        reporter: [['html', { open: 'never' }]],
        timeout: Duration.toMillis(Duration.seconds(60)),
        use: { trace: 'retain-on-failure', screenshot: 'only-on-failure' },
        projects: [{ name: 'test', testMatch: '**/*.spec.ts' }],
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { config };
