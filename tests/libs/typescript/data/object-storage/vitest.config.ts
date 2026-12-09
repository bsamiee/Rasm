import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { vitestConfig } from '@rasm/testing/vitest';
import { defaultExclude, defineConfig } from 'vitest/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAME = '@rasm/test-object-storage';
const WORKERS = '**/*.workers.test.ts';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    test: {
        ...vitestConfig.base,
        projects: [
            {
                plugins: [vitestConfig.bounded],
                test: {
                    name: `${NAME} node`,
                    exclude: [...defaultExclude, WORKERS, '**/*.spec.ts'],
                    pool: 'forks',
                    isolate: true,
                },
            },
            {
                plugins: [cloudflareTest({ config: true })],
                test: {
                    name: `${NAME} workers`,
                    include: [WORKERS],
                },
            },
        ],
    },
});
