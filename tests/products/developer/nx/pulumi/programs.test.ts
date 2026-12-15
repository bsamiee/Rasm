import pulumi from '@rasm/nx-pulumi';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { computeAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import { describe, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACES = { 'package.json': '{"name":"root","workspaces":["packages/*"]}' };
const PROGRAM = { name: 'infra', bin: './stacks.mjs' };
const PROJECT = '{"name":"infra","runtime":"nodejs"}';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Pulumi programs and the packages running them', () => {
    it.for([
        { case: 'a Pulumi.json beside a string bin', stated: { bin: './stacks.mjs' }, project: true, program: true },
        { case: 'a Pulumi.json beside a one-command bin record', stated: { bin: { stacks: './stacks.mjs' } }, project: true, program: true },
        { case: 'a string bin and @pulumi/pulumi with no Pulumi.json', stated: { bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*' } }, project: false, program: false },
        { case: 'a Pulumi.json with no bin', stated: {}, project: true, program: false },
        { case: 'a Pulumi.json beside a two-command bin record', stated: { bin: { up: './stacks.mjs', down: './stacks.mjs' } }, project: true, program: false },
    ])('runs package as program ($program) where it holds $case', async ({ stated, project, program }, { workspace }) => {
        const graph = await workspace.write({ ...WORKSPACES, 'packages/program/package.json': Formatter.formatJson({ name: 'program', ...stated }), ...(project && { 'packages/program/Pulumi.json': PROJECT }) }).graph(pulumi);

        expect('deploy' in (graph.nodes['program']?.data.targets ?? {})).toBe(program);
    });

    it('runs the program for each package holding at its root the file the program manifest names, where a project.json or the workspaces anchor it', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...WORKSPACES,
                'packages/infra/package.json': Formatter.formatJson({ ...PROGRAM, nx: { metadata: { pulumi: { appConfig: 'hosting.config.ts' } } } }),
                'packages/infra/stacks.mjs': 'export {};\n',
                'packages/infra/Pulumi.json': PROJECT,
                'packages/site/package.json': '{"name":"site"}',
                'packages/site/hosting.config.ts': 'export default {};\n',
                'packages/nested/package.json': '{"name":"nested"}',
                'packages/nested/server/hosting.config.ts': 'export default {};\n',
                'packages/dependent/package.json': Formatter.formatJson({ name: 'dependent', dependencies: { infra: 'workspace:*' } }),
                'packages/silent/package.json': Formatter.formatJson({ ...PROGRAM, name: 'silent' }),
                'packages/silent/Pulumi.json': PROJECT,
                'tools/marked/project.json': '{"name":"marked"}',
                'tools/marked/package.json': Formatter.formatJson({ ...PROGRAM, name: 'marked' }),
                'tools/marked/Pulumi.json': PROJECT,
                'tools/unlisted/package.json': Formatter.formatJson({ ...PROGRAM, name: 'unlisted' }),
                'tools/unlisted/Pulumi.json': PROJECT,
                'tools/unlisted/hosting.config.ts': 'export default {};\n',
            })
            .graph(pulumi);

        expect(Record.mapEntries(graph.nodes, ({ data: { root, targets = {} } }) => [root, 'deploy' in targets])).toStrictEqual({
            'packages/infra': true,
            'packages/site': true,
            'packages/nested': false,
            'packages/dependent': false,
            'packages/silent': true,
            'tools/marked': true,
        });
    });

    it('deploys hosted package after codegen target of program and its build target, and selects deployment when that build needs new output', async ({ workspace }) => {
        const runtime = 'shared/runtime.json';
        const stories = 'shared/storybook.json';
        const graph = await workspace
            .write({
                ...WORKSPACES,
                'packages/infra/package.json': Formatter.formatJson({
                    ...PROGRAM,
                    nx: {
                        metadata: { pulumi: { appConfig: 'hosting.config.ts' } },
                        targets: { codegen: { inputs: [] } },
                    },
                }),
                'packages/infra/Pulumi.json': Formatter.formatJson({ name: 'infra', runtime: 'nodejs', packages: { provider: { source: 'terraform-provider', version: '1.0.0' } } }),
                'packages/infra/stacks.mjs': 'export {};',
                'packages/site/package.json': Formatter.formatJson({
                    name: 'site',
                    nx: {
                        targets: {
                            build: { command: 'true', cache: true, inputs: [`{workspaceRoot}/${runtime}`], outputs: ['{projectRoot}/worker'] },
                            'build-storybook': { command: 'true', cache: true, inputs: [`{workspaceRoot}/${stories}`], outputs: ['{projectRoot}/stories'] },
                        },
                    },
                }),
                'packages/site/hosting.config.ts': 'export default {};',
                [runtime]: '{}',
                [stories]: '{}',
            })
            .graph(pulumi);
        const { dependencies } = Workspace.taskGraph({ graph, projects: ['site'], targets: ['install', 'deploy', 'dry-run'] });
        const nxJson = readNxJson(workspace.root);
        const affected = async (file: string) => {
            const { affectedTaskIds } = await computeAffectedTasks({ projectGraph: graph, nxJson, targets: ['deploy'], touchedFiles: calculateFileChanges([file]) });
            return [...affectedTaskIds].filter((id) => id.startsWith('site:')).toSorted();
        };
        const [runtimeChange, storyChange] = await Promise.all([affected(runtime), affected(stories)]);

        expect({
            install: dependencies['site:install']?.map(({ id }) => id).toSorted(),
            deploy: dependencies['site:deploy']?.map(({ id }) => id).toSorted(),
            preview: dependencies['site:dry-run']?.map(({ id }) => id).toSorted(),
            runtimeChange,
            storyChange,
        }).toStrictEqual({
            install: ['infra:codegen', 'infra:install', 'site:build'],
            deploy: ['infra:codegen', 'site:build'],
            preview: ['infra:codegen'],
            runtimeChange: ['site:deploy'],
            storyChange: [],
        });
    });

    it('orders and hashes the hosted program by project name even when its folder holds glob characters and Nx name differs from package name', async ({ workspace }) => {
        const entry = 'packages/[infra]/stacks.mjs';
        const unrelated = 'packages/i/stacks.mjs';
        const graph = await workspace
            .write({
                ...WORKSPACES,
                'packages/[infra]/package.json': Formatter.formatJson({ ...PROGRAM, nx: { name: 'stacks', metadata: { pulumi: { appConfig: 'hosting.config.ts' } } } }),
                'packages/i/package.json': Formatter.formatJson({ ...PROGRAM, name: 'other' }),
                'packages/site/package.json': Formatter.formatJson({ name: 'site', nx: { targets: { build: { command: 'true' } } } }),
                'packages/site/hosting.config.ts': 'export default {};',
                'packages/[infra]/Pulumi.json': PROJECT,
                'packages/i/Pulumi.json': PROJECT,
                [entry]: 'export {};',
                [unrelated]: 'export {};',
            })
            .graph(pulumi);
        const { dependencies } = Workspace.taskGraph({ graph, projects: ['site'], targets: ['install'] });
        const { files } = await workspace.planned({ graph, project: 'site', target: 'install' });

        expect({ dependencies: dependencies['site:install']?.map(({ id }) => id).toSorted(), hashesProgram: files.includes(entry), hashesUnrelated: files.includes(unrelated) }).toStrictEqual({
            dependencies: ['site:build', 'stacks:install'],
            hashesProgram: true,
            hashesUnrelated: false,
        });
    });

    it('derives the codegen compiler from the dependency whose installed manifest provides tsc and honors *TargetName overrides with zero fabricated tags', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...WORKSPACES,
                'packages/infra/package.json': Formatter.formatJson({
                    ...PROGRAM,
                    devDependencies: { '@typescript/native': '*' },
                }),
                'packages/infra/Pulumi.json': Formatter.formatJson({ name: 'infra', runtime: 'nodejs', packages: { provider: { source: 'terraform-provider', version: '1.0.0' } } }),
                'packages/infra/stacks.mjs': 'export {};',
                'packages/infra/node_modules/@typescript/native/package.json': '{"name":"typescript","version":"7.0.0","exports":"./index.js","bin":{"tsc":"./bin/tsc"}}',
                'packages/infra/node_modules/@typescript/native/index.js': 'export {};',
            })
            .graph(pulumi, { codegenTargetName: 'gen-sdks', deployTargetName: 'ship', dryRunTargetName: 'plan', upgradeTargetName: 'bump' });

        const infra = graph.nodes['infra']?.data;

        expect(infra?.metadata).toMatchObject({ technologies: ['pulumi'] });
        expect(infra?.tags?.filter((tag) => !tag.startsWith('npm:')) ?? []).toStrictEqual([]);
        expect(infra?.targets?.['gen-sdks']?.inputs).toContainEqual({ externalDependencies: ['@pulumi/pulumi', '@types/node', '@typescript/native'] });
        expect(['ship', 'plan', 'bump', 'clean'].every((target) => target in (infra?.targets ?? {}))).toBe(true);
        expect([infra?.targets?.['bump']?.executor, infra?.targets?.['bump']?.options, 'upgrade' in (infra?.targets ?? {})]).toStrictEqual(['@rasm/nx:upgrade', { commands: [{ executor: '@rasm/nx-pulumi:upgrade', options: {} }] }, false]);
    });

    it('resolves sibling project.json program names and invalidates cached hosts when a hosting program is added later', async ({ workspace }) => {
        await workspace
            .write({
                ...WORKSPACES,
                'packages/site/package.json': Formatter.formatJson({ name: 'site', nx: { targets: { build: { command: 'true' } } } }),
                'packages/site/hosting.config.ts': 'export default {};\n',
            })
            .graph(pulumi);

        const graph = await workspace
            .write({
                'tools/cloud/project.json': '{"name":"cloud-infra"}',
                'tools/cloud/package.json': Formatter.formatJson({ ...PROGRAM, name: '@scope/infra', nx: { metadata: { pulumi: { appConfig: 'hosting.config.ts' } } } }),
                'tools/cloud/stacks.mjs': 'export {};\n',
                'tools/cloud/Pulumi.json': PROJECT,
            })
            .graph(pulumi);
        const { dependencies } = Workspace.taskGraph({ graph, projects: ['site'], targets: ['install'] });

        expect(dependencies['site:install']?.map(({ id }) => id).toSorted()).toStrictEqual(['cloud-infra:install', 'site:build']);
    });

    it('wires a hybrid hosted project with an nx:noop build aggregator to its build and traverses transitive build outputs', async ({ workspace }) => {
        const runtime = 'shared/runtime.json';
        const graph = await workspace
            .write({
                ...WORKSPACES,
                'packages/infra/package.json': Formatter.formatJson({ ...PROGRAM, nx: { metadata: { pulumi: { appConfig: 'hosting.config.ts' } } } }),
                'packages/infra/stacks.mjs': 'export {};\n',
                'packages/infra/Pulumi.json': PROJECT,
                'packages/site/package.json': Formatter.formatJson({
                    name: 'site',
                    nx: {
                        targets: {
                            build: { executor: 'nx:noop', dependsOn: [{ target: 'build--*' }], inputs: ['default', { externalDependencies: [] }] },
                            'build--vite': { command: 'true', cache: true, inputs: [`{workspaceRoot}/${runtime}`], outputs: ['{projectRoot}/dist'] },
                        },
                    },
                }),
                'packages/site/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"outDir":"dist"}}',
                'packages/site/vite.config.ts': 'export default {};\n',
                'packages/site/hosting.config.ts': 'export default {};\n',
                [runtime]: '{}',
            })
            .graph(pulumi);
        const nxJson = readNxJson(workspace.root);
        const { affectedTaskIds } = await computeAffectedTasks({ projectGraph: graph, nxJson, targets: ['deploy'], touchedFiles: calculateFileChanges([runtime]) });

        expect(graph.nodes['site']?.data.targets?.['deploy']?.dependsOn).toContain('build');
        expect(graph.nodes['site']?.data.targets?.['deploy']?.inputs).toContainEqual({ dependentTasksOutputFiles: '**/*', transitive: true });
        expect([...affectedTaskIds].filter((id) => id.startsWith('site:')).toSorted()).toStrictEqual(['site:deploy']);
        expect(
            Workspace.taskGraph({ graph, projects: ['site'], targets: ['deploy'] })
                .dependencies['site:deploy']?.map(({ id }) => id)
                .toSorted(),
        ).toStrictEqual(['site:build']);
    });
});
