import { join, parse } from 'node:path';
import type { Node } from '@rasm/nx-dotnet/targets';
import { shimmed, it as workspaced } from '@rasm/testing/nx';
import { Record } from 'effect';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STUB = { report: '.stub/report.json' } as const;
const SERVERLESS = { UseSharedCompilation: 'false' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const mode = (configuration: string, stated: Partial<(typeof Node.Encoded)['evaluated']> = {}): (typeof Node.Encoded)['evaluated'] => ({ configuration, outputs: [], published: [], documents: [], packed: '', ...stated });

const node = (file: string, stated: Partial<typeof Node.Encoded> = {}): typeof Node.Encoded => ({
    file,
    name: parse(file).name,
    language: 'C#',
    platform: 'AnyCPU',
    frameworks: [],
    test: false,
    packable: false,
    publishable: false,
    pushed: false,
    versioned: false,
    evaluated: mode('Debug'),
    declared: [],
    references: [],
    inputs: [],
    loaded: [],
    bases: [],
    packages: [],
    locks: [],
    restored: [],
    results: [],
    platforms: [],
    implicit: [],
    tags: [],
    environment: [],
    runtime: [],
    external: [],
    releases: null,
    ...stated,
});

const report = (nodes: readonly (typeof Node.Encoded)[]) => ({ [STUB.report]: JSON.stringify({ nodes, solutions: {}, failures: [], evaluated: [], probed: [], variables: [] }) });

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
    shimmed(folder, { dotnet: `[ "$1" = --version ] && exec /bin/cat ${folder}/version\nexec /bin/cat ${STUB.report}` });
    return { folder };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { it, mode, node, report, reported };
