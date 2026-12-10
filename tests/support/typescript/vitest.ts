import { join } from 'node:path';
import { Boolean, Function } from 'effect';
import type { Plugin, TestUserConfig } from 'vitest/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const artifacts = join(import.meta.dirname, '../../../.artifacts/vitest');

// --- [COMPOSITION] ---------------------------------------------------------------------

const vitestConfig = {
    artifacts,
    bounded: {
        name: 'process-timeout',
        configureVitest: ({
            vitest: {
                config: { inspector },
            },
            project,
        }) =>
            Boolean.match(project.config.pool === 'forks' && inspector.enabled !== true && !inspector.openInMainProcess, {
                onTrue: () => {
                    Object.assign(project.config, { execArgv: [...project.config.execArgv, `--process-timeout=${10 * 60_000}ms`, '--process-timeout-worker-stacks'] });
                },
                onFalse: Function.constVoid,
            }),
    } satisfies Plugin,
    base: {
        allowOnly: false,
        testTimeout: 30_000,
        hookTimeout: 30_000,
        restoreMocks: true,
        restoreRandom: true,
        unstubEnvs: true,
        unstubGlobals: true,
        execArgv: ['--disable-warning=ExperimentalWarning'],
        chaiConfig: { includeStack: true, truncateThreshold: 0 },
        attachmentsDir: join(artifacts, 'attachments'),
        silent: 'passed-only',
        env: { CI: 'false' },
        injectCjsGlobals: false,
        benchmark: { include: ['tests/benchmarks/typescript/**/*.bench.ts'] },
    } satisfies TestUserConfig,
    long: {
        testTimeout: 5 * 60_000,
        hookTimeout: 5 * 60_000,
    } satisfies TestUserConfig,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { vitestConfig };
