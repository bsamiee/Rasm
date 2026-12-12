import { vitestConfig } from '@rasm/testing/vitest';
import { defineConfig } from 'vitest/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ test: vitestConfig.benchmark(import.meta.dirname, ['suites/**/*.bench.ts']) });
