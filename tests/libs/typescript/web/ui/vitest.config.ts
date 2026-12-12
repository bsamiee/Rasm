import { join } from 'node:path';
import { pid } from 'node:process';
import { vitestConfig } from '@rasm/testing/vitest';
import { Theme } from '@rasm/web-ui/theme';
import { ThemePlugin } from '@rasm/web-ui/theme.node';
import { playwright } from '@vitest/browser-playwright';
import { defaultExclude, defineConfig } from 'vitest/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BROWSER = '**/*.browser.test.ts';
const NAME = '@rasm/test-web-ui';
const ARTIFACTS = join(vitestConfig.artifacts, NAME);

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    test: {
        ...vitestConfig.base,
        projects: [
            {
                plugins: [vitestConfig.bounded],
                test: {
                    name: `${NAME} node`,
                    exclude: [...defaultExclude, BROWSER],
                    pool: 'forks',
                    isolate: true,
                },
            },
            {
                plugins: [ThemePlugin(Theme.default)],
                optimizeDeps: { include: ['effect/ui/html/testing', 'effect/ui/testing'] },
                test: {
                    name: `${NAME} browser`,
                    include: [BROWSER],
                    browser: {
                        enabled: true,
                        provider: playwright(),
                        headless: true,
                        instances: [{ browser: 'chromium' }],
                        locators: { errorFormat: 'aria' },
                        screenshotDirectory: join(ARTIFACTS, 'screenshots'),
                        trace: { mode: 'retain-on-failure', tracesDir: join(ARTIFACTS, 'traces', String(pid)) },
                    },
                },
            },
        ],
    },
});
