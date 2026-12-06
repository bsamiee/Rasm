import { join, parse } from 'node:path';
import { prependPath, it as workspaced } from '@rasm/testing/nx';
import { Record } from 'effect';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STUB = { report: '.stub/report.json' } as const;
const SERVERLESS = { UseSharedCompilation: 'false' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const mode = (configuration: string, stated: Readonly<Record<string, unknown>> = {}) => ({ configuration, outputs: [], published: [], documents: [], packed: '', testFrameworks: [], ...stated });

const node = (file: string, stated: Readonly<Record<string, unknown>> = {}) => ({
    file,
    name: parse(file).name,
    projectType: 'library',
    language: 'C#',
    platform: 'AnyCPU',
    frameworks: [],
    test: false,
    testHost: null,
    benchmarks: [],
    packable: false,
    publishable: false,
    versioned: false,
    evaluated: mode('Debug'),
    declared: [],
    references: [],
    inputs: [],
    testInputs: [],
    bases: [],
    packages: [],
    locks: [],
    restored: [],
    assetsFile: '',
    testResults: '',
    platforms: [],
    implicit: [],
    environment: [],
    runtime: [],
    releases: null,
    ...stated,
});

const report = (nodes: readonly ReturnType<typeof node>[]) => ({ [STUB.report]: JSON.stringify({ nodes, solutions: {}, failures: [], evaluated: [], probed: [], variables: [] }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = workspaced.extend('serverless', { auto: true }, ({}, { onCleanup }) => {
    Record.toEntries(SERVERLESS).forEach(([name, value]) => {
        vi.stubEnv(name, value);
    });
    onCleanup(() => {
        vi.unstubAllEnvs();
    });
    return SERVERLESS;
});

const reported = it.extend('analyzer', { auto: true }, ({ workspace }) => {
    const folder = join(workspace.root, '.stub', 'dotnet');
    prependPath(folder, { dotnet: `[ "$1" = --version ] && exec /bin/cat ${folder}/version\nexec /bin/cat ${STUB.report}` });
    return { folder };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { it, mode, node, report, reported };
