import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { vitestConfig } from '@rasm/testing/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig.withWorkers(import.meta.dirname, cloudflareTest({ config: true }), {
    docker: { test: { ...vitestConfig.long, include: ['postgres.test.ts', 'clickhouse.test.ts'] } },
});
