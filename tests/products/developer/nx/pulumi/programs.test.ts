import { createNodes } from '@rasm/nx-pulumi';
import { refused } from '@rasm/testing/errors';
import { it, taskGraph } from '@rasm/testing/nx';
import { readNxJson } from 'nx/src/config/nx-json';
import { HashPlanInspector } from 'nx/src/hasher/hash-plan-inspector';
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

    it('refuses a workspace manifest that is no JSON, naming the decode failure', async ({ workspace }) => {
        const read = workspace.write({ ...WORKSPACES, 'packages/torn/package.json': '{ "name": ' }).graph({ createNodes });

        await expect(read).rejects.toSatisfy(refused(/^Expected a valid JSON string/u));
    });

    it('deploys the declared hosted build and selects deployment when that build needs new output', async ({ workspace }) => {
        const runtime = 'shared/runtime.json';
        const stories = 'shared/storybook.json';
        const graph = await workspace
            .write({
                ...WORKSPACES,
                'packages/infra/package.json': JSON.stringify({
                    ...PROGRAM,
                    nx: {
                        metadata: { pulumi: { hosts: { config: 'hosting.config.ts', buildTarget: 'build--vite' }, packages: { provider: { source: 'terraform-provider', version: '1.0.0' } } } },
                        targets: { 'codegen--pulumi': { inputs: [] } },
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
            preview: dependencies['site:dry-run--pulumi']?.map(({ id }) => id),
            runtimeChange,
            storyChange,
        }).toStrictEqual({
            install: ['infra:codegen--pulumi', 'infra:install--pulumi', 'site:build--vite'],
            deploy: ['infra:codegen--pulumi', 'infra:deploy--pulumi', 'site:build--vite'],
            preview: ['infra:codegen--pulumi'],
            runtimeChange: ['site:deploy', 'site:deploy--pulumi'],
            storyChange: [],
        });
    });

    it.for([
        { source: 'project.json', folder: 'infra', named: {}, files: { 'packages/infra/project.json': '{"name":"stacks"}' } },
        { source: 'package.json nx.name', folder: 'infra', named: { name: 'stacks' }, files: {} },
        { source: 'a package folder containing glob characters', folder: '[infra]', named: { name: 'stacks' }, files: {} },
    ])('orders and hashes the hosted program under its Nx project name from $source', async ({ folder, named, files }, { workspace }) => {
        const [entry, unrelated] = [`packages/${folder}/stacks.mjs`, 'packages/i/stacks.mjs'];
        const graph = await workspace
            .write({
                ...WORKSPACES,
                ...files,
                [`packages/${folder}/package.json`]: JSON.stringify({ ...PROGRAM, nx: { ...named, metadata: { pulumi: { hosts: 'hosting.config.ts' } } } }),
                'packages/i/package.json': JSON.stringify({ ...PROGRAM, name: 'other' }),
                'packages/site/package.json': JSON.stringify({ name: 'site', nx: { targets: { 'build--tsc': { command: 'true' } } } }),
                'packages/site/hosting.config.ts': 'export default {};',
                [entry]: 'export {};',
                [unrelated]: 'export {};',
            })
            .graph({ createNodes });
        const { dependencies } = taskGraph(graph, ['site'], ['deploy--pulumi']);
        const inspector = new HashPlanInspector(graph, workspace.root);
        await inspector.init();
        const nxJson = readNxJson(workspace.root);
        const affected = async (file: string) => {
            const { affectedTaskIds } = await computeAffectedTasks({ projectGraph: graph, nxJson, targets: ['deploy--pulumi', 'build--tsc'], touchedFiles: calculateFileChanges([file]) });
            return [...affectedTaskIds].sort();
        };
        const [programChange, unrelatedChange] = await Promise.all([affected(entry), affected(unrelated)]);
        const hashed = inspector.inspectTaskInputs({ project: 'site', target: 'deploy--pulumi' })['site:deploy--pulumi']?.files;

        expect({
            dependencies: dependencies['site:deploy--pulumi']?.map(({ id }) => id).sort(),
            hashesProgram: hashed?.includes(entry),
            hashesUnrelated: hashed?.includes(unrelated),
            programChange,
            unrelatedChange,
        }).toStrictEqual({ dependencies: ['site:build--tsc', 'stacks:deploy--pulumi'], hashesProgram: true, hashesUnrelated: false, programChange: ['site:deploy--pulumi', 'stacks:deploy--pulumi'], unrelatedChange: ['other:deploy--pulumi'] });
    });
});
