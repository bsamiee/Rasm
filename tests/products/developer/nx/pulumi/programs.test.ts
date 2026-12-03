import { createNodes } from '@rasm/nx-pulumi';
import { it, taskGraph } from '@rasm/testing/nx';
import { readNxJson } from 'nx/src/config/nx-json';
import { computeAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACES = { 'package.json': '{"name":"root","workspaces":["packages/*"]}' };
const PROGRAM = { name: 'infra', bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*' } };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Pulumi programs and the packages running them', () => {
    it.for([
        { case: 'a string bin and @pulumi/pulumi in dependencies', bin: './stacks.mjs', declared: 'dependencies', program: true },
        { case: 'a one-command bin record and @pulumi/pulumi in devDependencies', bin: { stacks: './stacks.mjs' }, declared: 'devDependencies', program: true },
        { case: 'a string bin and no @pulumi/pulumi', bin: './stacks.mjs', declared: undefined, program: false },
        { case: '@pulumi/pulumi and no bin', bin: undefined, declared: 'dependencies', program: false },
        { case: '@pulumi/pulumi and an empty bin record', bin: {}, declared: 'dependencies', program: false },
        { case: '@pulumi/pulumi and a two-command bin record', bin: { up: './stacks.mjs', down: './stacks.mjs' }, declared: 'dependencies', program: false },
    ])('runs a package as a program ($program) where its manifest states $case', async ({ bin, declared, program }, { workspace }) => {
        const manifest = JSON.stringify({ name: 'program', ...(bin === undefined ? {} : { bin }), ...(declared === undefined ? {} : { [declared]: { '@pulumi/pulumi': '*' } }) });

        const graph = await workspace.write({ ...WORKSPACES, 'packages/program/package.json': manifest }).graph({ createNodes });

        expect('deploy--pulumi' in (graph.nodes['program']?.data.targets ?? {})).toBe(program);
    });

    it('runs the program for each package holding at its root the file the program manifest names, where a project.json or the workspaces anchor it', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...WORKSPACES,
                'packages/infra/package.json': JSON.stringify({ ...PROGRAM, nx: { metadata: { pulumi: { hosts: 'hosting.config.ts' } } } }),
                'packages/site/package.json': '{"name":"site"}',
                'packages/site/hosting.config.ts': 'export default {};\n',
                'packages/nested/package.json': '{"name":"nested"}',
                'packages/nested/server/hosting.config.ts': 'export default {};\n',
                'packages/dependent/package.json': JSON.stringify({ name: 'dependent', dependencies: { infra: 'workspace:*' } }),
                'packages/silent/package.json': JSON.stringify({ ...PROGRAM, name: 'silent' }),
                'tools/marked/project.json': '{"name":"marked"}',
                'tools/marked/package.json': JSON.stringify({ ...PROGRAM, name: 'marked' }),
                'tools/unlisted/package.json': JSON.stringify({ ...PROGRAM, name: 'unlisted' }),
                'tools/unlisted/hosting.config.ts': 'export default {};\n',
            })
            .graph({ createNodes });

        expect(Object.fromEntries(Object.values(graph.nodes).map(({ data: { root, targets = {} } }) => [root, 'deploy--pulumi' in targets]))).toStrictEqual({
            'packages/infra': true,
            'packages/site': true,
            'packages/nested': false,
            'packages/dependent': false,
            'packages/silent': true,
            'tools/marked': true,
        });
    });

    it.for([
        { case: 'the build target its hosts name', hosts: { config: 'hosting.config.ts', buildTargetName: 'build--vite' }, builds: ['site:build--vite'], storyChange: [] },
        { case: 'every build target where its hosts name none', hosts: 'hosting.config.ts', builds: ['site:build--storybook', 'site:build--vite'], storyChange: ['site:deploy', 'site:deploy--pulumi'] },
    ])('deploys a hosted package after the codegen targets of the program and $case, and selects its deployment when such a build needs new output', async ({ hosts, builds, storyChange: selected }, { workspace }) => {
        const runtime = 'shared/runtime.json';
        const stories = 'shared/storybook.json';
        const graph = await workspace
            .write({
                ...WORKSPACES,
                'packages/infra/package.json': JSON.stringify({
                    ...PROGRAM,
                    nx: {
                        metadata: { pulumi: { hosts, packages: { provider: { source: 'terraform-provider', version: '1.0.0' } } } },
                        targets: { 'codegen--pulumi': { inputs: [] }, 'codegen--schema': { command: 'true', inputs: [] } },
                    },
                }),
                'packages/infra/stacks.mjs': 'export {};',
                'packages/site/package.json': JSON.stringify({
                    name: 'site',
                    nx: {
                        targets: {
                            'build--vite': { command: 'true', cache: true, inputs: [`{workspaceRoot}/${runtime}`], outputs: ['{projectRoot}/worker'] },
                            'build--storybook': { command: 'true', cache: true, inputs: [`{workspaceRoot}/${stories}`], outputs: ['{projectRoot}/stories'] },
                        },
                    },
                }),
                'packages/site/hosting.config.ts': 'export default {};',
                [runtime]: '{}',
                [stories]: '{}',
            })
            .graph({ createNodes });
        const { dependencies } = taskGraph(graph, ['site'], ['install', 'deploy', 'dry-run']);
        const nxJson = readNxJson(workspace.root);
        const affected = async (file: string) => {
            const { affectedTaskIds } = await computeAffectedTasks({ projectGraph: graph, nxJson, targets: ['deploy', 'deploy--pulumi'], touchedFiles: calculateFileChanges([file]) });
            return [...affectedTaskIds].filter((id) => id.startsWith('site:')).sort();
        };
        const [runtimeChange, storyChange] = await Promise.all([affected(runtime), affected(stories)]);

        expect({
            install: dependencies['site:install--pulumi']?.map(({ id }) => id).sort(),
            deploy: dependencies['site:deploy--pulumi']?.map(({ id }) => id).sort(),
            preview: dependencies['site:dry-run--pulumi']?.map(({ id }) => id).sort(),
            runtimeChange,
            storyChange,
        }).toStrictEqual({
            install: ['infra:codegen--pulumi', 'infra:codegen--schema', 'infra:install--pulumi', ...builds],
            deploy: ['infra:codegen--pulumi', 'infra:codegen--schema', 'infra:deploy--pulumi', ...builds],
            preview: ['infra:codegen--pulumi', 'infra:codegen--schema'],
            runtimeChange: ['site:deploy', 'site:deploy--pulumi'],
            storyChange: selected,
        });
    });

    it('orders and hashes the hosted program by its folder, which holds glob characters, where its Nx project name differs from its package name', async ({ workspace }) => {
        const [entry, unrelated] = ['packages/[infra]/stacks.mjs', 'packages/i/stacks.mjs'];
        const graph = await workspace
            .write({
                ...WORKSPACES,
                'packages/[infra]/package.json': JSON.stringify({ ...PROGRAM, nx: { name: 'stacks', metadata: { pulumi: { hosts: 'hosting.config.ts' } } } }),
                'packages/i/package.json': JSON.stringify({ ...PROGRAM, name: 'other' }),
                'packages/site/package.json': JSON.stringify({ name: 'site', nx: { targets: { 'build--tsc': { command: 'true' } } } }),
                'packages/site/hosting.config.ts': 'export default {};',
                [entry]: 'export {};',
                [unrelated]: 'export {};',
            })
            .graph({ createNodes });
        const { dependencies } = taskGraph(graph, ['site'], ['deploy--pulumi']);
        const { files } = await workspace.planned(graph, 'site', 'deploy--pulumi');

        expect({ dependencies: dependencies['site:deploy--pulumi']?.map(({ id }) => id).sort(), hashesProgram: files.includes(entry), hashesUnrelated: files.includes(unrelated) }).toStrictEqual({
            dependencies: ['site:build--tsc', 'stacks:deploy--pulumi'],
            hashesProgram: true,
            hashesUnrelated: false,
        });
    });
});
