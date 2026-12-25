import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { vitestConfig } from '@rasm/testing/vitest/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { projects: { workers: { plugins: [cloudflareTest({ config: true })], test: { deps: { optimizer: { ssr: { enabled: true, include: ['@rasm/database > sqlite3-parser'] } } } } } } });
