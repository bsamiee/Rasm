import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { vitestConfig } from '@rasm/testing/vitest';
import { defineConfig } from 'vitest/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAME = '@rasm/test-database';
const DOCKER = ['postgres.test.ts', 'clickhouse.test.ts'] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    test: {
        ...vitestConfig.base,
        projects: [
            ...vitestConfig.withWorkers(NAME, cloudflareTest({ config: true }), DOCKER),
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
        ],
    },
});
