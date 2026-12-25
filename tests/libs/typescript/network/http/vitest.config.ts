import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { vitestConfig } from '@rasm/testing/vitest/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { projects: { workers: { plugins: [cloudflareTest({ config: true })] } } });
