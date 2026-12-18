import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { vitestConfig } from '@rasm/testing/vitest';
import { Duration } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const containerTimeout = Duration.toMillis('5 minutes');

export default vitestConfig(import.meta.dirname, { workers: cloudflareTest({ config: true }), parts: { node: { test: { testTimeout: containerTimeout, hookTimeout: containerTimeout } } } });
