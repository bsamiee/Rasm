import { vitestConfig } from '@rasm/testing/vitest';
import { defineConfig } from 'vitest/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    root: import.meta.dirname,
    plugins: [vitestConfig.bounded],
    test: {
        ...vitestConfig.base,
        ...vitestConfig.long,
        name: '@rasm/e2e-portfolio',
        include: ['rendering.test.ts'],
        pool: 'forks',
        isolate: true,
    },
});
