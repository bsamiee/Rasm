import { join, parse } from 'node:path';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { vi } from 'vitest';

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it
    .extend('serverless', { auto: true }, ({}) => {
        vi.stubEnv('UseSharedCompilation', 'false');
    })
    .extend('analyzer', ({ workspace }) => {
        const folder = join(workspace.root, '.stub', 'dotnet');
        const report = '.stub/report.json';
        workspace.write({ '.stub/dotnet/version': '10.0.100' });
        workspace.commands({ dotnet: `[ "$1" = --version ] && exec /bin/cat ${folder}/version\n[ "$1" = publish ] && /bin/mkdir -p "$4" && exec /usr/bin/touch "$4/MsbuildAnalyzer.dll"\nexec /bin/cat ${report}` }, { folder });
        return { folder, report };
    })
    .extend('report', ({ analyzer }) => (stated: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, unknown> & { readonly evaluated?: Record.ReadonlyRecord<string, unknown> }>) => ({
        [analyzer.report]: Formatter.formatJson({
            nodes: Record.toEntries(stated).map(([file, { evaluated, ...node }]) => ({
                file,
                name: parse(file).name,
                projectType: 'library',
                language: 'C#',
                platform: 'AnyCPU',
                targetExt: '.dll',
                frameworks: [],
                test: false,
                testHost: null,
                benchHost: null,
                benchmarks: [],
                packable: false,
                publishable: false,
                version: null,
                evaluated: { configuration: 'Debug', outputs: [], published: [], documents: [], packed: '', testFrameworks: [], ...evaluated },
                declared: [],
                references: [],
                inputs: [],
                imports: [],
                testInputs: [],
                bases: [],
                packages: [],
                locks: [],
                restored: [],
                assetsFile: '',
                testResults: '',
                platforms: [],
                implicit: [],
                testPackages: [],
                environment: [],
                runtime: [],
                checks: [],
                artifacts: '.artifacts/dotnet',
                artifactsName: '',
                releases: null,
                ...node,
            })),
            solutions: {},
            failures: [],
            evaluated: [],
            probed: [],
            variables: [],
        }),
    }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
