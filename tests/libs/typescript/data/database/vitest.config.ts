import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { vitestConfig } from '@rasm/testing/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig.withWorkers(import.meta.dirname, cloudflareTest({ config: true }), {
    workers: { test: { deps: { optimizer: { ssr: { enabled: true, include: ['@rasm/database > sqlite3-parser'] } } } } },
    docker: { test: { ...vitestConfig.long, include: ['dialects/postgres/pg.test.ts', 'dialects/clickhouse.test.ts'] } },
});
