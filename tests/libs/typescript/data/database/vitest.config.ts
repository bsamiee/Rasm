import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { vitestConfig } from '@rasm/testing/vitest';
import { defaultExclude, defineConfig } from 'vitest/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAME = '@rasm/test-database';
const WORKERS = '**/*.workers.test.ts';
const DOCKER = ['postgres.test.ts', 'clickhouse.test.ts'] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    test: {
        ...vitestConfig.base,
        projects: [
            {
                plugins: [vitestConfig.bounded],
                test: {
                    name: `${NAME} unit`,
                    exclude: [...defaultExclude, WORKERS, ...DOCKER, '**/*.spec.ts'],
                    pool: 'forks',
                    isolate: true,
                },
            },
            {
                plugins: [vitestConfig.bounded],
                test: {
                    ...vitestConfig.long,
                    name: `${NAME} docker`,
                    include: [...DOCKER],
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
