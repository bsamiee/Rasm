import { defaultExclude, defineConfig } from 'vitest/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAME = '@rasm/test-ssh';
const UNIT = ['config.test.ts', 'key.test.ts', 'mux-sftp-protocol.test.ts'] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    root: import.meta.dirname,
    test: {
        testTimeout: 30_000,
        hookTimeout: 30_000,
        projects: [
            {
                test: {
                    name: `${NAME} unit`,
                    include: [...UNIT],
                    pool: 'threads',
                    isolate: false,
                },
            },
            {
                test: {
                    name: `${NAME} integration`,
                    exclude: [...defaultExclude, ...UNIT, '**/*.spec.ts'],
                    globalSetup: ['./global-setup.ts'],
                    testTimeout: 5 * 60_000,
                    hookTimeout: 5 * 60_000,
                    pool: 'forks',
                    isolate: true,
                },
            },
        ],
    },
});
