import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { vitestConfig } from '@rasm/testing/vitest';
import { Duration } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const containerTimeout = Duration.toMillis('5 minutes');

export default vitestConfig(import.meta.dirname, {
    workers: cloudflareTest({ config: true }),
    parts: { workers: { test: { deps: { optimizer: { ssr: { enabled: true, include: ['@rasm/database > sqlite3-parser'] } } } } }, docker: { test: { include: ['dialects/postgres/pg.test.ts', 'dialects/clickhouse.test.ts'], testTimeout: containerTimeout, hookTimeout: containerTimeout } } },
});
