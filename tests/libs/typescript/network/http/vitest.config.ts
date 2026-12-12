import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { vitestConfig } from '@rasm/testing/vitest';
import { defineConfig } from 'vitest/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    test: {
        ...vitestConfig.base,
        projects: vitestConfig.withWorkers('@rasm/test-http', cloudflareTest({ config: true })),
    },
});
