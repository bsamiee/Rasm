import { vitestConfig } from '@rasm/testing/vitest';
import { defineConfig } from 'vitest/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    plugins: [vitestConfig.bounded],
    test: {
        ...vitestConfig.base,
        name: '@rasm/test-varaq',
        include: ['**/*.test.ts'],
        pool: 'forks',
        isolate: true,
    },
});
