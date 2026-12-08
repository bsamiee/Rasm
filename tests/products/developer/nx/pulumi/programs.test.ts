import pulumi from '@rasm/nx-pulumi';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Formatter, Record } from 'effect';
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
        { case: 'a string bin and @pulumi/pulumi in dependencies', stated: { bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*' } }, program: true },
        { case: 'a one-command bin record and @pulumi/pulumi in devDependencies', stated: { bin: { stacks: './stacks.mjs' }, devDependencies: { '@pulumi/pulumi': '*' } }, program: true },
        { case: 'a string bin and no @pulumi/pulumi', stated: { bin: './stacks.mjs' }, program: false },
        { case: '@pulumi/pulumi and no bin', stated: { dependencies: { '@pulumi/pulumi': '*' } }, program: false },
        { case: '@pulumi/pulumi and an empty bin record', stated: { bin: {}, dependencies: { '@pulumi/pulumi': '*' } }, program: false },
        { case: '@pulumi/pulumi and a two-command bin record', stated: { bin: { up: './stacks.mjs', down: './stacks.mjs' }, dependencies: { '@pulumi/pulumi': '*' } }, program: false },
    ])('runs a package as a program ($program) where its manifest states $case', async ({ stated, program }, { workspace }) => {
        const graph = await workspace.write({ ...WORKSPACES, 'packages/program/package.json': Formatter.formatJson({ name: 'program', ...stated }) }).graph(pulumi);

        expect('deploy' in (graph.nodes['program']?.data.targets ?? {})).toBe(program);
    });

    it('runs the program for each package holding at its root the file the program manifest names, where a project.json or the workspaces anchor it', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...WORKSPACES,
                'packages/infra/package.json': Formatter.formatJson({ ...PROGRAM, nx: { metadata: { pulumi: { hosts: { config: 'hosting.config.ts' } } } } }),
                'packages/infra/stacks.mjs': 'export {};\n',
                'packages/site/package.json': '{"name":"site"}',
                'packages/site/hosting.config.ts': 'export default {};\n',
                'packages/nested/package.json': '{"name":"nested"}',
                'packages/nested/server/hosting.config.ts': 'export default {};\n',
                'packages/dependent/package.json': Formatter.formatJson({ name: 'dependent', dependencies: { infra: 'workspace:*' } }),
                'packages/silent/package.json': Formatter.formatJson({ ...PROGRAM, name: 'silent' }),
                'tools/marked/project.json': '{"name":"marked"}',
                'tools/marked/package.json': Formatter.formatJson({ ...PROGRAM, name: 'marked' }),
                'tools/unlisted/package.json': Formatter.formatJson({ ...PROGRAM, name: 'unlisted' }),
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

    it.for([
        { case: 'the build target its hosts name', hosts: { config: 'hosting.config.ts', buildTargetName: 'build--vite' }, builds: ['site:build--vite'], storyChange: [] },
        { case: 'the default build target where its hosts name none', hosts: { config: 'hosting.config.ts' }, builds: ['site:build'], storyChange: [] },
    ])('deploys a hosted package after the codegen target of the program and $case, and selects its deployment when such a build needs new output', async ({ hosts, builds, storyChange: selected }, { workspace }) => {
        const runtime = 'shared/runtime.json';
        const stories = 'shared/storybook.json';
        const graph = await workspace
            .write({
                ...WORKSPACES,
                'packages/infra/package.json': Formatter.formatJson({
                    ...PROGRAM,
                    nx: {
                        metadata: { pulumi: { hosts, packages: { provider: { source: 'terraform-provider', version: '1.0.0' } } } },
                        targets: { codegen: { inputs: [] } },
                    },
                }),
                'packages/infra/stacks.mjs': 'export {};',
                'packages/site/package.json': Formatter.formatJson({
                    name: 'site',
                    nx: {
                        targets: {
                            build: { command: 'true', cache: true, inputs: [`{workspaceRoot}/${runtime}`], outputs: ['{projectRoot}/worker'] },
                            'build--vite': { command: 'true', cache: true, inputs: [`{workspaceRoot}/${runtime}`], outputs: ['{projectRoot}/worker'] },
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
            install: ['infra:codegen', 'infra:install', ...builds],
            deploy: ['infra:codegen', 'infra:deploy', ...builds],
            preview: ['infra:codegen'],
            runtimeChange: ['site:deploy'],
            storyChange: selected,
        });
    });

    it('orders and hashes the hosted program by project name even when its folder holds glob characters and Nx name differs from package name', async ({ workspace }) => {
        const [entry, unrelated] = ['packages/[infra]/stacks.mjs', 'packages/i/stacks.mjs'];
        const graph = await workspace
            .write({
                ...WORKSPACES,
                'packages/[infra]/package.json': Formatter.formatJson({ ...PROGRAM, nx: { name: 'stacks', metadata: { pulumi: { hosts: { config: 'hosting.config.ts' } } } } }),
                'packages/i/package.json': Formatter.formatJson({ ...PROGRAM, name: 'other' }),
                'packages/site/package.json': Formatter.formatJson({ name: 'site', nx: { targets: { build: { command: 'true' } } } }),
                'packages/site/hosting.config.ts': 'export default {};',
                [entry]: 'export {};',
                [unrelated]: 'export {};',
            })
            .graph(pulumi);
        const { dependencies } = Workspace.taskGraph({ graph, projects: ['site'], targets: ['deploy'] });
        const { files } = await workspace.planned({ graph, project: 'site', target: 'deploy' });

        expect({ dependencies: dependencies['site:deploy']?.map(({ id }) => id).toSorted(), hashesProgram: files.includes(entry), hashesUnrelated: files.includes(unrelated) }).toStrictEqual({
            dependencies: ['site:build', 'stacks:deploy'],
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
                    nx: { metadata: { pulumi: { packages: { provider: { source: 'terraform-provider', version: '1.0.0' } } } } },
                }),
                'packages/infra/stacks.mjs': 'export {};',
                'packages/infra/node_modules/@typescript/native/package.json': '{"name":"typescript","version":"7.0.0","exports":"./index.js","bin":{"tsc":"./bin/tsc"}}',
                'packages/infra/node_modules/@typescript/native/index.js': 'export {};',
            })
            .graph(pulumi, { codegenTargetName: 'gen-sdks', deployTargetName: 'ship', dryRunTargetName: 'plan', upgradePulumiTargetName: 'upgrade--sdks', upgradeTargetName: 'bump' });

        const infra = graph.nodes['infra']?.data;

        expect(infra?.metadata).toMatchObject({ technologies: ['pulumi'] });
        expect(infra?.tags?.filter((tag) => !tag.startsWith('npm:')) ?? []).toStrictEqual([]);
        expect(infra?.targets?.['gen-sdks']?.inputs).toContainEqual({ externalDependencies: ['@pulumi/pulumi', '@types/node', '@typescript/native'] });
        expect(['ship', 'plan', 'upgrade--sdks', 'bump', 'clean'].every((target) => target in (infra?.targets ?? {}))).toBe(true);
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
                'tools/cloud/package.json': Formatter.formatJson({ ...PROGRAM, name: '@scope/infra', nx: { metadata: { pulumi: { hosts: { config: 'hosting.config.ts' } } } } }),
                'tools/cloud/stacks.mjs': 'export {};\n',
            })
            .graph(pulumi);
        const { dependencies } = Workspace.taskGraph({ graph, projects: ['site'], targets: ['deploy'] });

        expect(dependencies['site:deploy']?.map(({ id }) => id).toSorted()).toStrictEqual(['cloud-infra:deploy', 'site:build']);
    });
});
